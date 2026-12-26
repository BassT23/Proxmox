#!/bin/bash
# shellcheck disable=SC2002,SC2015,SC2016,SC2086,SC2209,SC2317

##########
# Update #
##########

# Legacy bootstrap compatibility mirror.  Pre-metadata clients discover the
# product version by parsing this literal line from update.sh.  Runtime code
# uses product-metadata.sh as the canonical source and tests must keep these
# values aligned.
VERSION="5.2"

# Critical identity, mutation, and integrity gates remain fatal regardless of
# Continue after errors. Optional snapshot/backup outcomes use their own policy.
SAFETY_FAILURE=false
# Continue-on-error keeps processing later targets, but real target failures
# must still produce a non-zero final update result.
UPDATE_FAILURE=false
UPDATE_WARNING=false
UPDATE_WARNING_REAL=false
UPDATE_WARNING_RC=10
UPDATE_RESULT_RECORDED=false
UPDATE_RESULT_TARGET=""
UPDATE_SELECTION_NOOP=false
UPDATE_ABORT_AFTER_CURRENT_TARGET=false
UPDATE_POST_CHECK_PENDING_TARGET=""
POST_UPDATE_STATUS_CAPTURE_RC=0
APT_DPKG_LOCK_TIMEOUT=60
APT_INDEX_REFRESH_TIMEOUT=120
SINGLE_TARGET_EXECUTED=false
TARGET_SELECTION_RUNTIME_ERROR=false
# Informational commands share the normal EXIT trap so that their cleanup and
# exit-code handling remain centralized, but they are not update runs and must
# never emit an update summary.
NON_UPDATE_COMMAND=false
declare -a PACKAGE_MUTATION_TARGETS=()
declare -a OPTIONAL_PROTECTION_DIAGNOSTICS=()
declare -A PACKAGE_MUTATION_KEYS=()
declare -A PACKAGE_MUTATION_OPERATIONS=()
declare -A UPDATE_TARGET_OPTIONAL_WARNINGS=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_STEP=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_RC=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_MESSAGE=()
declare -A UPDATE_TARGET_APT_MUTATION_UNVERIFIED=()
UPDATE_ACTIVE_APT_MUTATION_KEY=""
declare -A UPDATE_PENDING_BEFORE=()
declare -A UPDATE_PENDING_BEFORE_OPERATION_ID=()
UPDATE_PENDING_BEFORE_FAILURE_REASON=""
UPDATE_PENDING_BEFORE_FAILURE_RC=""
declare -A DPKG_REPAIR_CHECKED=()

# Variable / Function
LOCAL_FILES="${UU_LOCAL_FILES:-/etc/ultimate-updater}"
PRODUCT_METADATA_FILE="${UU_PRODUCT_METADATA_FILE:-$LOCAL_FILES/product-metadata.sh}"
if [[ ! -f "$PRODUCT_METADATA_FILE" ]]; then
  PRODUCT_METADATA_FILE="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/product-metadata.sh"
fi
if [[ -f "$PRODUCT_METADATA_FILE" ]]; then
  # shellcheck disable=SC1090
  . "$PRODUCT_METADATA_FILE"
fi
PRODUCT_VERSION="${PRODUCT_VERSION:-5.2}"
BETA_VERSION="${BETA_VERSION:-}"
VERSION="$PRODUCT_VERSION"
TEMP_FOLDER="/root/Ultimate-Updater-Temp"
TEMP_STATE_DIR="${UU_TEMP_STATE_DIR:-$LOCAL_FILES/temp}"
JOB_RUNTIME_OWNED=false
JOB_RUNTIME_WORK_DIR="${UU_JOB_WORK_DIR:-}"
RUNTIME_CANON_LOG_FILE=""
RUNTIME_CANON_ERROR_LOG_FILE=""
CHECK_OUTPUT_FILE="${UU_CHECK_OUTPUT_FILE:-$LOCAL_FILES/check-output}"
MAIL_OUTPUT_FILE="${UU_MAIL_OUTPUT_FILE:-$LOCAL_FILES/mail-output}"
UPDATE_RUN_STARTED_AT="${UU_UPDATE_RUN_STARTED_AT:-$(date -u '+%Y-%m-%dT%H:%M:%SZ')}"
CONFIG_FILE="$LOCAL_FILES/update.conf"
CHECK_SCRIPT="${UU_CHECK_SCRIPT:-$LOCAL_FILES/check-updates.sh}"
USER_SCRIPTS="${USER_SCRIPTS:-$LOCAL_FILES/scripts.d}"
TARGET_RUNTIME_FILE="${TARGET_RUNTIME_FILE:-$LOCAL_FILES/target-runtime.sh}"
if [[ -f "$TARGET_RUNTIME_FILE" ]]; then
  # shellcheck disable=SC1090,SC1091
  . "$TARGET_RUNTIME_FILE"
else
  # These indirect transport calls are used by the legacy-compatible paths
  # below when an older installation has no shared runtime helper yet.
  # shellcheck disable=SC2317,SC2329
  RUN_LOCAL_COMMAND() { "$@"; }
  RUN_PCT_COMMAND() { local target_id="$1"; shift; pct exec "$target_id" -- "$@"; }
  RUN_SSH_COMMAND() { local host="$1" port="$2" user="$3"; shift 3; ssh -q -o BatchMode=yes -o ConnectTimeout=5 -p "$port" "$user@$host" "$@"; }
  PROXMOX_TASK_RUNTIME_UNAVAILABLE_FOR() {
    local arg
    case "${1:-}:${2:-}" in
      pct:snapshot|pct:delsnapshot|pct:start|pct:shutdown|pct:stop|pct:reboot|pct:push|pct:fstrim|qm:snapshot|qm:delsnapshot|qm:start|qm:shutdown|qm:stop|qm:reboot|qm:suspend|qm:resume|vzdump:*) return 0 ;;
      ssh:*) return 0 ;;
    esac
    for arg in "$@"; do
      [[ "$arg" =~ ^(pct|qm)[[:space:]]+(snapshot|delsnapshot|start|shutdown|stop|reboot|suspend|resume|push|fstrim)[[:space:]]+[0-9]{1,9}([[:space:]]|$) ]] && return 0
      [[ "$arg" =~ ^vzdump[[:space:]]+[0-9]{1,9}([[:space:]]|$) ]] && return 0
    done
    return 1
  }
  RUN_PROXMOX_COMMAND() {
    if PROXMOX_TASK_RUNTIME_UNAVAILABLE_FOR "$@"; then
      printf 'Proxmox task synchronization helper is unavailable; refusing an unverified task.\n' >&2
      return 78
    fi
    if [[ "${DEBUG:-false}" == true ]]; then "$@"; else "$@" >/dev/null 2>&1; fi
  }
  RUN_PROXMOX_CAPTURE() {
    local rc
    if PROXMOX_TASK_RUNTIME_UNAVAILABLE_FOR "$@"; then
      PROXMOX_CAPTURE_OUTPUT='Proxmox task synchronization helper is unavailable; refusing an unverified task.'
      printf '%s\n' "$PROXMOX_CAPTURE_OUTPUT" >&2
      return 78
    fi
    PROXMOX_CAPTURE_OUTPUT=$("$@" 2>&1); rc=$?
    [[ "${DEBUG:-false}" == true && -n "$PROXMOX_CAPTURE_OUTPUT" ]] && printf '%s\n' "$PROXMOX_CAPTURE_OUTPUT"
    return "$rc"
  }
fi

# Older installations may not have target-runtime.sh yet.  Keep the shared
# retry contract available for those callers without changing its semantics.
if ! declare -F UU_RETRY_READONLY_PROBE >/dev/null 2>&1; then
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
fi

# Execute one mutating step and retain its original result without running it
# again merely to obtain diagnostics.  Interactive runs keep native terminal
# fds; headless runs capture and replay combined output for the job log.
RUN_UPDATE_COMMAND() {
  local rc command_text apt_phase required_transport=auto
  if [[ "${CVM:-false}" == true && "${1:-}" == ssh ]]; then required_transport=ssh; fi
  if [[ "${CCONTAINER:-false}" == true && "${1:-}" == pct ]]; then required_transport=pct; fi
  if declare -F GUEST_LIFECYCLE_MUTATION_GUARD >/dev/null 2>&1 &&
    ! GUEST_LIFECYCLE_MUTATION_GUARD "$required_transport"; then
    return 41
  fi
  UPDATE_STEP_OUTPUT=""
  printf -v command_text '%s ' "$@"
  if EFFECTIVE_HEADLESS; then
    UPDATE_STEP_OUTPUT=$("$@" 2>&1)
    rc=$?
    [[ -n "$UPDATE_STEP_OUTPUT" ]] && printf '%s\n' "$UPDATE_STEP_OUTPUT"
  else
    "$@"
    rc=$?
    UPDATE_STEP_OUTPUT="The command output was streamed directly above."
  fi
  if [[ "$rc" -ne 0 ]]; then
    if [[ "$command_text" == *apt-get* || "$command_text" == *APT_COMMAND* ]]; then
      case "$command_text" in
        *apt-get*update*|*APT_COMMAND*update*) apt_phase=apt-index-refresh ;;
        *autoremove*) apt_phase=autoremove ;;
        *autoclean*) apt_phase=autoclean ;;
        *dist-upgrade*|*apt-get*upgrade*|*APT_COMMAND*upgrade*) apt_phase=apt-upgrade ;;
        *) apt_phase=apt-command ;;
      esac
      printf 'UU_APT_FAILURE phase=%s exit_code=%s\n' "$apt_phase" "$rc" >&2
      if [[ "$UPDATE_STEP_OUTPUT" != 'The command output was streamed directly above.' &&
        "$UPDATE_STEP_OUTPUT" =~ (Could.not.get.lock|Unable.to.acquire.*lock|dpkg.*lock|apt.*lists.*lock) ]]; then
        if [[ "$UPDATE_STEP_OUTPUT" == *'/var/lib/apt/lists/lock'* ]]; then
          printf 'UU_APT_LOCK_WAIT_FAILED lock=apt-index phase=%s exit_code=%s\n' "$apt_phase" "$rc" >&2
        elif [[ "$UPDATE_STEP_OUTPUT" == *'/var/lib/dpkg/'*lock* || "$UPDATE_STEP_OUTPUT" == *'dpkg frontend lock'* ]]; then
          printf 'UU_APT_LOCK_WAIT_FAILED lock=dpkg phase=%s exit_code=%s\n' "$apt_phase" "$rc" >&2
        else
          printf 'UU_APT_LOCK_WAIT_FAILED lock=unspecified phase=%s exit_code=%s\n' "$apt_phase" "$rc" >&2
        fi
      fi
    fi
  fi
  return "$rc"
}

# Track the exact target around a package-mutating APT command. A timeout or
# lost SSH transport does not prove that the remote/local package process has
# stopped, so the reservation must survive the EXIT trap until reconciliation.
RUN_APT_MUTATION() {
  local target="$1" kind="$2" key rc previous_active_key display_target
  shift 2
  key="$kind:$target"
  display_target="$target"
  [[ "$kind" != host || "$target" != host:* ]] || display_target="${target#host:}"
  previous_active_key="$UPDATE_ACTIVE_APT_MUTATION_KEY"
  UPDATE_ACTIVE_APT_MUTATION_KEY="$key"
  if RUN_UPDATE_COMMAND "$@"; then
    rc=0
  else
    rc=$?
  fi
  if [[ "$rc" -eq 124 || "$rc" -ge 128 || ( "$rc" -eq 255 && "$(printf '%s ' "$@")" == *ssh* ) ]]; then
    if [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$key]-}" ]]; then
      :
    elif [[ "$rc" -eq 124 ]]; then
      UPDATE_TARGET_APT_MUTATION_UNVERIFIED["$key"]="apt-command-timeout:$rc"
    elif [[ "$rc" -eq 255 && "$(printf '%s ' "$@")" == *ssh* ]]; then
      UPDATE_TARGET_APT_MUTATION_UNVERIFIED["$key"]="ssh-transport-lost:$rc"
    elif [[ "$rc" -ge 128 ]]; then
      UPDATE_TARGET_APT_MUTATION_UNVERIFIED["$key"]="apt-command-interrupted:$rc"
    fi
    UPDATE_FAILURE=true
    SAFETY_FAILURE=true
    [[ "${EXIT_ON_ERROR:-true}" == false ]] || UPDATE_ABORT_AFTER_CURRENT_TARGET=true
    printf 'APT_MUTATION_COMPLETION_UNVERIFIED target=%s:%s exit_code=%s; the package process may still be active, so its reservation is retained.\n' \
      "$kind" "$display_target" "$rc" >&2
  else
    UPDATE_ACTIVE_APT_MUTATION_KEY="$previous_active_key"
  fi
  return "$rc"
}

GUEST_APT_MUTATION_COMPLETION_UNVERIFIED() {
  local target="$1" kind="$2" key reason node exit_code=255 display_target
  key="$kind:$target"
  reason="${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$key]-}"
  [[ -n "$reason" ]] || return 0
  if [[ "$reason" == *:* ]]; then
    exit_code="${reason##*:}"
    reason="${reason%:*}"
    [[ "$exit_code" =~ ^[0-9]+$ ]] || exit_code=255
  fi
  UPDATE_FAILURE=true
  SAFETY_FAILURE=true
  GUEST_LIFECYCLE_ABORTED_TARGET="$target"
  GUEST_LIFECYCLE_ERROR=package_mutation_completion_unverified
  if [[ "$kind" == host && "$target" == host:* ]]; then
    node="${target#host:}"
    display_target="$node"
  else
    node="${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}"
    display_target="$target"
  fi
  printf 'PACKAGE_MUTATION_COMPLETION_UNVERIFIED target=%s:%s reason=%s; reservation retained and no post-update check or lifecycle action will run.\n' \
    "$kind" "$display_target" "$reason" >&2
  if declare -F STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
    UU_API_EXPECTED_TARGET_ID="$target" UU_API_EXPECTED_TARGET_KIND="$kind" \
      UU_API_EXPECTED_TARGET_NODE="$node" \
      STATUS_MODEL_UPDATE_RESULT "$target" failed "$exit_code" || \
        printf 'Could not persist the unverified remote APT result for %s.\n' "$key" >&2
  fi
  return 1
}

# Capture the package count before a mutating path or its post-check can
# replace the target record.  A missing/invalid count remains unknown; it is
# never interpreted as zero.
CAPTURE_UPDATE_PENDING_BEFORE() {
  local target="$1" target_type="${2:-}" target_node="${3:-}" status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}" count
  [[ -n "${UPDATE_PENDING_BEFORE["$target"]+set}" ]] && return 0
  # Remote workers do not receive the controller status file.  The controller
  # passes the validated pre-update observation explicitly; preserve even an
  # empty or invalid value here so the normal fail-closed writer can classify
  # it as unavailable/invalid rather than inventing a zero baseline.
  if [[ "${UU_UPDATE_PENDING_BEFORE_TARGET+x}" == x &&
    "$UU_UPDATE_PENDING_BEFORE_TARGET" == "$target" ]]; then
    UPDATE_PENDING_BEFORE["$target"]="${UU_UPDATE_PENDING_BEFORE-}"
    UPDATE_PENDING_BEFORE_OPERATION_ID["$target"]="${UU_PACKAGE_MUTATION_OPERATION_ID:-}"
    return 0
  fi
  if declare -F STATUS_MODEL_CAPTURE_PACKAGE_BASELINE >/dev/null 2>&1; then
    count=$(STATUS_MODEL_CAPTURE_PACKAGE_BASELINE "$status_file" "$target" "$target_type" "$target_node") || count=""
  else
    count=""
  fi
  UPDATE_PENDING_BEFORE["$target"]="$count"
  UPDATE_PENDING_BEFORE_OPERATION_ID["$target"]="${UU_PACKAGE_MUTATION_OPERATION_ID:-}"
}

# The legacy numeric CLI must use the same controller-owned remote handoff as
# the modern frontend.  In the recommended single-node installation the
# owning node does not have a persistent job-runner installation; the
# frontend stages the required runtime into a temporary remote workspace.
DISPATCH_SINGLE_TARGET_REMOTE() {
  local target="$1" dispatcher="$LOCAL_FILES/ultimate-updater"
  if [[ ! -x "$dispatcher" ]]; then
    dispatcher="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/ultimate-updater"
  fi
  if [[ ! -x "$dispatcher" ]]; then
    printf 'Remote single-target dispatcher is unavailable; update aborted.\n' >&2
    return 6
  fi
  if [[ "$HEADLESS" == true || "${RUN_FROM_CRON:-false}" == true ]]; then
    UU_NONINTERACTIVE=true "$dispatcher" update "$target"
  else
    "$dispatcher" update "$target"
  fi
}

HOST_UPDATE_TARGET_ID() {
  printf 'host:%s\n' "$(hostname -s 2>/dev/null || hostname)"
}

# A direct host update is allowed to recover from a missing preceding check,
# but only through the same target-scoped, read-only check that produces the
# authoritative package observation.  Do not let the generic baseline helper
# turn a missing or stale host record into permission to mutate packages.
HOST_UPDATE_BASELINE_FAILURE() {
  local target="$1" code="$2" message="$3"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  UPDATE_PENDING_BEFORE["$target"]=""
  UPDATE_FAILURE=true

  # Preserve the existing fail-closed status-model error contract when the
  # check produced a correctly identified host record.  If even that record
  # is unavailable, the stable stderr code remains the authoritative result.
  local pending_override=""
  [[ "$code" == PENDING_BEFORE_INVALID ]] && pending_override=invalid
  if [[ -f "$status_file" ]] && python3 - "$status_file" "$target" <<'PY'
import json
import sys

status_file, target_id = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
matches = [item for item in targets or []
           if isinstance(item, dict) and str(item.get("id")) == target_id
           and item.get("type") == "host"]
raise SystemExit(0 if len(matches) == 1 else 1)
PY
  then
    STATUS_MODEL_UPDATE_RESULT "$target" success 0 "" "" "" "$pending_override" || true
  fi
  printf '%s: %s\n' "$code" "$message" >&2
  return 1
}

HOST_UPDATE_BASELINE_PREFLIGHT() {
  local target="${1:-}"
  [[ -n "$target" ]] || target="$(HOST_UPDATE_TARGET_ID)"
  local host_node="${target#host:}"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local check_rc=0 baseline preflight_records preflight_generations preflight_diagnostics

  [[ -x "$CHECK_SCRIPT" ]] || {
    HOST_UPDATE_BASELINE_FAILURE "$target" PENDING_BEFORE_UNAVAILABLE \
      "host package baseline check is unavailable"
    return 1
  }

  mkdir -p -- "$TEMP_STATE_DIR" || {
    HOST_UPDATE_BASELINE_FAILURE "$target" PENDING_BEFORE_UNAVAILABLE \
      "host package baseline workspace is unavailable"
    return 1
  }
  preflight_records="$TEMP_STATE_DIR/host-update-preflight.${BASHPID:-$$}.records"
  preflight_generations="$preflight_records.generations"
  preflight_diagnostics="$preflight_records.diagnostics"
  rm -f -- "$preflight_records" "$preflight_generations" "$preflight_diagnostics"

  printf '%s\n' '--- Host package baseline preflight (read-only) ---'
  if STATUS_MODEL_NODE="$host_node" STATUS_MODEL_FILE="$status_file" \
    STATUS_MODEL_SCRIPT="$STATUS_MODEL_SCRIPT" \
    STATUS_MODEL_RECORD_FILE="$preflight_records" \
    STATUS_MODEL_GENERATION_FILE="$preflight_generations" \
    STATUS_MODEL_DIAGNOSTICS_FILE="$preflight_diagnostics" \
    STATUS_MODEL_PARTIAL=true UU_EXPLICIT_TARGET_CHECK=true \
    UU_SINGLE_TARGET_CHECK=true UU_CHECK_JOB_EXECUTION=true \
    UU_JOB_SOURCE=update-preflight UU_DEFER_NOTIFICATION=true TAG_OUTPUT=false \
    "$CHECK_SCRIPT" -u chost; then
    check_rc=0
  else
    check_rc=$?
  fi
  rm -f -- "$preflight_records" "$preflight_generations" "$preflight_diagnostics" \
    "$preflight_records.lock"
  if [[ "$check_rc" -ne 0 ]]; then
    HOST_UPDATE_BASELINE_FAILURE "$target" PENDING_BEFORE_UNAVAILABLE \
      "read-only host package baseline check failed"
    return 1
  fi

  if ! baseline=$(STATUS_MODEL_CAPTURE_PACKAGE_BASELINE \
    "$status_file" "$target" host "$host_node") ||
    ! [[ "$baseline" =~ ^[0-9]+$ ]]; then
    local baseline_failure_code=PENDING_BEFORE_UNAVAILABLE
    # A target record with a non-null package count exists but failed the
    # freshness/validity contract: classify that as invalid.  A missing
    # target or missing count remains unavailable.
    if [[ -f "$status_file" ]] && python3 - "$status_file" "$target" "$host_node" <<'PY'
import json
import sys

status_file, target_id, target_node = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
matches = [item for item in targets or []
           if isinstance(item, dict) and str(item.get("id")) == target_id
           and item.get("type") == "host" and item.get("node") == target_node]
if len(matches) != 1:
    raise SystemExit(1)
updates = matches[0].get("updates")
available = updates.get("available") if isinstance(updates, dict) else None
if available is None:
    raise SystemExit(1)
raise SystemExit(0)
PY
    then
      baseline_failure_code=PENDING_BEFORE_INVALID
    fi
    HOST_UPDATE_BASELINE_FAILURE "$target" "$baseline_failure_code" \
      "host package baseline is missing, invalid, or stale"
    return 1
  fi
  UPDATE_PENDING_BEFORE["$target"]="$baseline"
  # Keep the validated, current observation available to all later result
  # writers.  It must not be replaced by a post-update count.
  UU_UPDATE_PENDING_BEFORE_TARGET="$target"
  UU_UPDATE_PENDING_BEFORE="$baseline"
  return 0
}

# A stopped guest has deliberately not been package-checked by the normal
# read-only inventory.  Once the update lifecycle has passed its safety gates,
# the guest is running and reachable, so obtain a fresh package observation
# before any repair or package-manager mutation.  The observation is written
# to an isolated run directory; the authoritative status model remains
# invalidated until the normal post-update capture completes.
CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE() {
  local target="$1" kind="$2" target_node="${3:-}" apk_index_refreshed="${4:-false}"
  local source_files="$LOCAL_FILES" run_dir check_rc=0 baseline check_command
  local status_file record_file generation_file diagnostics_file failure_marker
  local failure_code failure_rc
  UPDATE_PENDING_BEFORE_FAILURE_REASON=""
  UPDATE_PENDING_BEFORE_FAILURE_RC=""
  [[ -n "$target" && ( "$kind" == lxc || "$kind" == vm ) ]] || return 1
  [[ "$apk_index_refreshed" == true || "$apk_index_refreshed" == false ]] || return 1
  [[ -n "$target_node" ]] ||
    target_node="${UU_API_EXPECTED_TARGET_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}}"
  if [[ ! -x "$CHECK_SCRIPT" ]]; then
    UPDATE_PENDING_BEFORE_FAILURE_REASON=PACKAGE_CHECK_SCRIPT_UNAVAILABLE
    return 1
  fi
  mkdir -p -- "$TEMP_STATE_DIR" || return 1
  run_dir=$(mktemp -d "$TEMP_STATE_DIR/update-baseline.XXXXXX") || return 1
  status_file="$run_dir/status.json"
  record_file="$run_dir/status.records"
  generation_file="$run_dir/status.generations"
  diagnostics_file="$run_dir/status.diagnostics"
  check_command=ccontainer
  [[ "$kind" == vm ]] && check_command=cvm

  # The check script writes only into its run-scoped temp path and supplied status
  # artifacts.  Keep its production helpers read-only and copy only the VM
  # profile needed to resolve the selected guest transport.
  mkdir -p -- "$run_dir/temp" "$run_dir/VMs" || {
    rm -rf -- "$run_dir"
    return 1
  }
  if [[ "$kind" == vm && -f "$source_files/VMs/$target" ]]; then
    cp -- "$source_files/VMs/$target" "$run_dir/VMs/$target" || {
      rm -rf -- "$run_dir"
      return 1
    }
  fi
  printf '%s\n' '{"schema_version":1,"generated_at":null,"targets":[]}' > "$status_file" || {
    rm -rf -- "$run_dir"
    return 1
  }

  LOCAL_FILES="$run_dir" UU_LOCAL_FILES="$run_dir" UU_JOB_WORK_DIR="$run_dir" \
  UU_TEMP_STATE_DIR="$run_dir/temp" UU_CHECK_OUTPUT_FILE="$run_dir/check-output" \
  UU_MAIL_OUTPUT_FILE="$run_dir/mail-output" UU_CHECK_OUTPUT_CAPTURE_ONLY=true \
  UU_JOB_RUNTIME_ACTIVE=true UU_JOB_RUNTIME_MANAGED=true CONFIG_FILE="$CONFIG_FILE" \
  STATUS_MODEL_SCRIPT="$STATUS_MODEL_SCRIPT" STATUS_MODEL_FILE="$status_file" \
  STATUS_MODEL_RECORD_FILE="$record_file" STATUS_MODEL_GENERATION_FILE="$generation_file" \
  STATUS_MODEL_DIAGNOSTICS_FILE="$diagnostics_file" STATUS_MODEL_NODE="$target_node" \
  TARGET_RUNTIME_FILE="${TARGET_RUNTIME_FILE:-$source_files/target-runtime.sh}" \
  CLUSTER_TARGET_FILE="${CLUSTER_TARGET_FILE:-$source_files/cluster-target.sh}" \
  INTERNAL_SSH_FILE="${INTERNAL_SSH_FILE:-$source_files/internal-ssh.sh}" \
  QGA_EXEC_SCRIPT="${QGA_EXEC_SCRIPT:-$source_files/qga-guest-exec.sh}" \
  WINDOWS_UPDATE_FILE="${WINDOWS_UPDATE_FILE:-$source_files/windows-update.sh}" \
  TAG_FILTER_FILE="$source_files/tag-filter.sh" \
  APT_COUNT_SCRIPT="${APT_COUNT_SCRIPT:-$source_files/apt-count.py}" \
  APT_COUNT_SHELL_SCRIPT="${APT_COUNT_SHELL_SCRIPT:-$source_files/apt-count.sh}" \
  RPM_COUNT_SCRIPT="${RPM_COUNT_SCRIPT:-$source_files/rpm-count.py}" \
  PACKAGE_COUNT_SCRIPT="${PACKAGE_COUNT_SCRIPT:-$source_files/package-count.sh}" \
  STATUS_MODEL_PARTIAL=true UU_EXPLICIT_TARGET_CHECK=true UU_SINGLE_TARGET_CHECK=true \
  UU_CHECK_JOB_EXECUTION=true UU_JOB_SOURCE=update-baseline UU_DEFER_NOTIFICATION=true \
  UU_APK_INDEX_ALREADY_REFRESHED="$apk_index_refreshed" TAG_OUTPUT=false \
  "$CHECK_SCRIPT" "$check_command" "$target" \
    >"$run_dir/check-output" 2>"$run_dir/check-error" || check_rc=$?

  if [[ "$check_rc" -ne 0 ]]; then
    failure_marker=$(grep '^PACKAGE_CHECK_FAILURE ' "$diagnostics_file" 2>/dev/null | tail -n 1 || true)
    failure_code=$(sed -n 's/.* code=\([A-Z0-9_]*\).*/\1/p' <<<"$failure_marker")
    failure_rc=$(sed -n 's/.* rc=\([0-9][0-9]*\).*/\1/p' <<<"$failure_marker")
    UPDATE_PENDING_BEFORE_FAILURE_REASON="${failure_code:-PACKAGE_CHECK_FAILED}"
    UPDATE_PENDING_BEFORE_FAILURE_RC="${failure_rc:-$check_rc}"
    if [[ "${DEBUG:-false}" == true ]]; then
      printf 'PACKAGE_BASELINE_CHECK_FAILED target=%s type=%s node=%s reason=%s command_exit_code=%s\n' \
        "$target" "$kind" "$target_node" "$UPDATE_PENDING_BEFORE_FAILURE_REASON" \
        "$UPDATE_PENDING_BEFORE_FAILURE_RC" >&2
      if [[ -s "$run_dir/check-error" ]]; then
        sed -E 's#([[:alpha:]][[:alnum:].+-]*://)[^/@[:space:]]+@#\1[REDACTED]@#g' \
          "$run_dir/check-error" >&2
      fi
      if [[ -s "$diagnostics_file" ]]; then
        sed -E 's#([[:alpha:]][[:alnum:].+-]*://)[^/@[:space:]]+@#\1[REDACTED]@#g' \
          "$diagnostics_file" >&2
      fi
    fi
    rm -rf -- "$run_dir"
    return 1
  fi
  if [[ ! -s "$status_file" ]]; then
    UPDATE_PENDING_BEFORE_FAILURE_REASON=PACKAGE_BASELINE_ARTIFACT_MISSING
    UPDATE_PENDING_BEFORE_FAILURE_RC=0
    rm -rf -- "$run_dir"
    return 1
  fi
  if ! baseline=$(STATUS_MODEL_CAPTURE_PACKAGE_BASELINE "$status_file" "$target" "$kind" "$target_node"); then
    UPDATE_PENDING_BEFORE_FAILURE_REASON=PACKAGE_BASELINE_PROVENANCE_INVALID
    UPDATE_PENDING_BEFORE_FAILURE_RC=0
    rm -rf -- "$run_dir"
    return 1
  fi
  if [[ ! "$baseline" =~ ^[0-9]+$ ]]; then
    UPDATE_PENDING_BEFORE_FAILURE_REASON=PACKAGE_BASELINE_COUNT_INVALID
    UPDATE_PENDING_BEFORE_FAILURE_RC=0
    rm -rf -- "$run_dir"
    return 1
  fi
  UPDATE_PENDING_BEFORE["$target"]="$baseline"
  # The controller may have handed the worker an older observation (for
  # example zero while a stopped guest was not checked).  Once the guest has
  # passed the lifecycle gates, the fresh observation is authoritative for
  # this update process and must also replace the inherited scalar handoff.
  UU_UPDATE_PENDING_BEFORE_TARGET="$target"
  UU_UPDATE_PENDING_BEFORE="$baseline"
  local mutation_key="$target|$kind|$target_node"
  UPDATE_PENDING_BEFORE_OPERATION_ID["$target"]="${PACKAGE_MUTATION_OPERATIONS["$mutation_key"]:-${UU_PACKAGE_MUTATION_OPERATION_ID:-}}"
  rm -rf -- "$run_dir"
  return 0
}

GUEST_UPDATE_PENDING_BASELINE_FAILURE() {
  local target="$1" label="$2" message="$3" rc="${4:-96}"
  UPDATE_PENDING_BEFORE["$target"]=""
  UPDATE_PENDING_BEFORE_OPERATION_ID["$target"]=""
  UU_UPDATE_PENDING_BEFORE_TARGET="$target"
  UU_UPDATE_PENDING_BEFORE=""
  ERROR_CODE="$rc"
  ID="$target"
  NAME="$label"
  ERROR_MSG="$message"
  RECORD_UPDATE_RESULT "$target" failed "$rc" || true
  ERROR
  return "$rc"
}

REQUIRE_EXISTING_GUEST_UPDATE_BASELINE() {
  local target="$1" kind="$2" target_node="${3:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}}"
  local mutation_key="$target|$kind|$target_node"
  local expected_operation_id="${PACKAGE_MUTATION_OPERATIONS["$mutation_key"]:-${UU_PACKAGE_MUTATION_OPERATION_ID:-}}"
  if [[ ! "${UPDATE_PENDING_BEFORE["$target"]-}" =~ ^[0-9]+$ ]]; then
    GUEST_UPDATE_PENDING_BASELINE_FAILURE "$target" "$kind $target" \
      "PENDING_BEFORE_UNAVAILABLE: no valid package baseline is available before package mutation for $kind $target" 96
    return 96
  fi
  if [[ -n "$expected_operation_id" &&
    "${UPDATE_PENDING_BEFORE_OPERATION_ID["$target"]-}" != "$expected_operation_id" ]]; then
    GUEST_UPDATE_PENDING_BASELINE_FAILURE "$target" "$kind $target" \
      "PENDING_BEFORE_INVALID: package baseline is not bound to the active mutation operation" 97
    return 97
  fi
  return 0
}

CAPTURE_GUEST_UPDATE_BASELINE() {
  local target="$1" kind="$2" target_node="${3:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}}"
  local apk_index_refreshed="${4:-false}" baseline_rc=0 baseline_message
  if ! CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE "$target" "$kind" "$target_node" "$apk_index_refreshed"; then
    baseline_message="PENDING_BEFORE_UNAVAILABLE: fresh package baseline could not be collected before package mutation for $kind $target"
    if [[ -n "$UPDATE_PENDING_BEFORE_FAILURE_REASON" ]]; then
      baseline_message+="; $UPDATE_PENDING_BEFORE_FAILURE_REASON"
      [[ "$UPDATE_PENDING_BEFORE_FAILURE_RC" =~ ^[0-9]+$ ]] &&
        baseline_message+=" (original command exit code $UPDATE_PENDING_BEFORE_FAILURE_RC)"
    fi
    GUEST_UPDATE_PENDING_BASELINE_FAILURE "$target" "$kind $target" \
      "$baseline_message" 96
    return 96
  fi
  if REQUIRE_EXISTING_GUEST_UPDATE_BASELINE "$target" "$kind" "$target_node"; then
    return 0
  else
    baseline_rc=$?
  fi
  return "$baseline_rc"
}

REFRESH_GUEST_PACKAGE_BASELINE() {
  local target="$1" kind="$2" manager="$3" transport="$4"
  local target_node="${5:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}}"
  local refresh_rc=0 refresh_command="" skip_lxc_apk_refresh=false
  case "$manager:$transport" in
    apk:pct)
      refresh_command='apk update'
      skip_lxc_apk_refresh=true
      if RUN_UPDATE_COMMAND pct exec "$target" -- ash -c "$refresh_command"; then :; else refresh_rc=$?; fi
      ;;
    apk:ssh)
      refresh_command='apk update'
      if RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER@$IP" apk update; then :; else refresh_rc=$?; fi
      ;;
    apk:qga)
      refresh_command='apk update'
      if RUN_QEMU_COMMAND "$target" -- ash -c "$refresh_command"; then :; else refresh_rc=$?; fi
      ;;
    dnf:pct|yum:pct)
      if [[ "$manager" == dnf ]]; then refresh_command='dnf -y makecache --refresh'; else refresh_command='yum -y makecache'; fi
      if RUN_UPDATE_COMMAND pct exec "$target" -- bash -c "$refresh_command"; then :; else refresh_rc=$?; fi
      ;;
    dnf:ssh|yum:ssh)
      if [[ "$manager" == dnf ]]; then refresh_command='dnf -y makecache --refresh'; else refresh_command='yum -y makecache'; fi
      if RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER@$IP" "$refresh_command"; then :; else refresh_rc=$?; fi
      ;;
    dnf:qga|yum:qga)
      if [[ "$manager" == dnf ]]; then refresh_command='dnf -y makecache --refresh'; else refresh_command='yum -y makecache'; fi
      if RUN_QEMU_COMMAND "$target" -- bash -c "$refresh_command"; then :; else refresh_rc=$?; fi
      ;;
    pkg:ssh)
      refresh_command='pkg update'
      if RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER@$IP" pkg update; then :; else refresh_rc=$?; fi
      ;;
    pkg:qga)
      refresh_command='pkg update'
      if RUN_QEMU_COMMAND "$target" -- tcsh -c "$refresh_command"; then :; else refresh_rc=$?; fi
      ;;
    *)
      printf 'Unsupported package baseline refresh path: %s/%s\n' "$manager" "$transport" >&2
      return 2
      ;;
  esac
  if [[ "$refresh_rc" -ne 0 ]]; then
    local refresh_output="${UPDATE_STEP_OUTPUT:-${QEMU_EXEC_OUTPUT:-}}"
    GUEST_UPDATE_PENDING_BASELINE_FAILURE "$target" "$kind $target" \
      "${manager^^}_INDEX_REFRESH_FAILED: package index refresh failed (exit code $refresh_rc)${refresh_output:+: $refresh_output}" "$refresh_rc"
    return "$refresh_rc"
  fi
  CAPTURE_GUEST_UPDATE_BASELINE "$target" "$kind" "$target_node" "$skip_lxc_apk_refresh"
}

RESTORE_STOPPED_LXC() {
  local target="$1"
  RUN_PROXMOX_COMMAND pct shutdown "$target" || return 1
  [[ "$(timeout 10 pct status "$target" 2>/dev/null)" == "status: stopped" ]] || return 1
  PROXMOX_TASK_GUARD_RECONCILE lxc "$target" \
    "${UU_PACKAGE_MUTATION_OPERATION_ID:-${UU_PROXMOX_TASK_OPERATION_ID:-}}" \
    "${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}" stopped
}

RESTORE_STOPPED_VM() {
  local target="$1"
  RUN_PROXMOX_COMMAND qm shutdown "$target" || return 1
  [[ "$(timeout 10 qm status "$target" 2>/dev/null)" == "status: stopped" ]] || return 1
  PROXMOX_TASK_GUARD_RECONCILE vm "$target" \
    "${UU_PACKAGE_MUTATION_OPERATION_ID:-${UU_PROXMOX_TASK_OPERATION_ID:-}}" \
    "${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}" stopped
}

GUEST_LIFECYCLE_TARGET=""
GUEST_LIFECYCLE_KIND=""
GUEST_LIFECYCLE_ORIGINAL_STATE=""
GUEST_LIFECYCLE_STARTED_BY_JOB=false
GUEST_LIFECYCLE_BOOT_MARKER=""
GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=false
GUEST_LIFECYCLE_ERROR=""
GUEST_LIFECYCLE_ABORTED_TARGET=""
GUEST_LIFECYCLE_FAILURE_CODE=""
GUEST_LIFECYCLE_VM_TRANSPORT=""

GUEST_LIFECYCLE_VM_SSH_COMMAND() {
  local target="$1" command_text="$2" ssh_state=3 quoted_command windows_command="${3:-false}"
  local profile="$LOCAL_FILES/VMs/$target"
  IP=""; USER=root; SSH_VM_PORT=22
  if [[ -f "$profile" ]]; then
    IP=$(awk -F'"' '/^IP=/ {print $2; exit}' "$profile")
    USER=$(awk -F'"' '/^USER=/ {print $2; exit}' "$profile")
    USER="${USER:-root}"
    SSH_VM_PORT=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2; exit}' "$profile")
    SSH_VM_PORT="${SSH_VM_PORT:-22}"
  fi
  if declare -F INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
    if INTERNAL_SSH_TARGET_STATE vm "$target"; then ssh_state=0; else ssh_state=$?; fi
    case "$ssh_state" in 0|3) ;; 1) return 3 ;; *) return 2 ;; esac
  fi
  if [[ "$ssh_state" == 0 ]]; then
    INTERNAL_SSH_RESOLVE_VM "$target" "${IP:-}" "${USER:-root}" "${SSH_VM_PORT:-22}" || return 2
    [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 3
    IP="${INTERNAL_SSH_HOST:-${IP:-}}"
    USER="${INTERNAL_SSH_USER:-${USER:-root}}"
    SSH_VM_PORT="${INTERNAL_SSH_PORT:-${SSH_VM_PORT:-22}}"
    INTERNAL_SSH_USE_IDENTITY
  elif [[ -n "$IP" ]]; then
    if declare -F INTERNAL_SSH_RESOLVE_VM >/dev/null 2>&1; then
      INTERNAL_SSH_RESOLVE_VM "$target" "$IP" "$USER" "$SSH_VM_PORT" || return 2
      [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 3
      IP="${INTERNAL_SSH_HOST:-$IP}"
      USER="${INTERNAL_SSH_USER:-$USER}"
      SSH_VM_PORT="${INTERNAL_SSH_PORT:-$SSH_VM_PORT}"
      INTERNAL_SSH_USE_IDENTITY
    fi
  else
    return 3
  fi
  # POSIX single-quote escaping works with the remote login shell and does not
  # rely on Bash-only $'...' quoting for the multiline probe script.
  if [[ "$windows_command" == true ]]; then
    RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" \
      "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $command_text"
  else
    declare -F UU_SHELL_QUOTE_POSIX >/dev/null 2>&1 || return 78
    quoted_command=$(UU_SHELL_QUOTE_POSIX "$command_text") || return 78
    RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "sh -c $quoted_command"
  fi
}

GUEST_LIFECYCLE_PROBE() {
  PROXMOX_GUEST_LIFECYCLE_PROBE "$@"
}

GUEST_LIFECYCLE_TARGET_OPERATION_ID() {
  local target="$1" kind="$2" entry entry_id entry_kind entry_node key operation="" candidate
  case "$kind" in container) kind=lxc ;; esac
  GUEST_LIFECYCLE_OPERATION_ID=""
  # Resolve the operation from the same target-scoped reservation list used
  # to complete it. This avoids borrowing the last PVE task's mutable global
  # operation ID when a job processes multiple guests.
  if declare -p PACKAGE_MUTATION_TARGETS >/dev/null 2>&1 &&
    declare -p PACKAGE_MUTATION_OPERATIONS >/dev/null 2>&1; then
    for entry in "${PACKAGE_MUTATION_TARGETS[@]}"; do
      IFS='|' read -r entry_id entry_kind entry_node <<< "$entry"
      [[ "$entry_id" == "$target" && "$entry_kind" == "$kind" ]] || continue
      key="$entry_id|$entry_kind|$entry_node"
      candidate="${PACKAGE_MUTATION_OPERATIONS[$key]-}"
      [[ -n "$candidate" ]] || continue
      if [[ -n "$operation" && "$operation" != "$candidate" ]]; then
        return 1
      fi
      operation="$candidate"
    done
  fi
  if [[ -n "$operation" ]]; then
    GUEST_LIFECYCLE_OPERATION_ID="$operation"
    return 0
  fi
  # Remote workers do not hold the controller's associative reservation map;
  # accept only the operation explicitly handed off for this remote run.
  if [[ "${UU_REMOTE_NODE_HANDOFF:-false}" == true &&
    "${UU_PACKAGE_MUTATION_OPERATION_ID:-}" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ ]]; then
    GUEST_LIFECYCLE_OPERATION_ID="$UU_PACKAGE_MUTATION_OPERATION_ID"
  fi
  return 0
}

GUEST_LIFECYCLE_BEGIN() {
  local kind="$1" target="$2" original_state="${3:-running}" started_by_job="${4:-false}"
  local probe rc classification transport
  GUEST_LIFECYCLE_TARGET="$target"
  GUEST_LIFECYCLE_KIND="$kind"
  GUEST_LIFECYCLE_ORIGINAL_STATE="$original_state"
  GUEST_LIFECYCLE_STARTED_BY_JOB="$started_by_job"
  GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=false
  GUEST_LIFECYCLE_BOOT_MARKER=""
  GUEST_LIFECYCLE_ERROR=""
  GUEST_LIFECYCLE_ABORTED_TARGET=""
  GUEST_LIFECYCLE_FAILURE_CODE=""
  GUEST_LIFECYCLE_VM_TRANSPORT=""
  if ! declare -F PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL >/dev/null 2>&1; then
    PROXMOX_GUEST_TEMPLATE_STATE=unknown
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=runtime_unavailable
  fi
  if ! declare -F PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL >/dev/null 2>&1 ||
    ! PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL "$kind" "$target"; then
    if [[ "${PROXMOX_GUEST_TEMPLATE_STATE:-unknown}" == template ]]; then
      GUEST_LIFECYCLE_ERROR="template_target:$kind:$target"
      GUEST_LIFECYCLE_FAILURE_CODE=TEMPLATE_TARGET
    else
      GUEST_LIFECYCLE_ERROR="guest_config_unverified:$kind:$target:${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-runtime_unavailable}"
      GUEST_LIFECYCLE_FAILURE_CODE=PROXMOX_GUEST_CONFIG_UNVERIFIED
    fi
    return 46
  fi
  if [[ "$started_by_job" == true ]]; then
    probe=$(PROXMOX_GUEST_WAIT_READY GUEST_LIFECYCLE_PROBE "$kind" "$target") || rc=$?
  else
    probe=$(GUEST_LIFECYCLE_PROBE "$kind" "$target") || rc=$?
  fi
  if [[ "${rc:-0}" != 0 ]]; then
    local observation
    classification=$(GUEST_LIFECYCLE_PROBE_CLASSIFICATION "$probe")
    GUEST_LIFECYCLE_SET_FAILURE_CLASS "$classification"
    observation=$(GUEST_LIFECYCLE_PROBE_OBSERVATION "$probe")
    GUEST_LIFECYCLE_ERROR="initial_probe_failed:$rc;original=$original_state;observed=$observation"
    return "$rc"
  fi
  GUEST_LIFECYCLE_BOOT_MARKER=$(GUEST_LIFECYCLE_PROBE_MARKER "$probe")
  [[ -n "${GUEST_LIFECYCLE_BOOT_MARKER:-}" ]] || { GUEST_LIFECYCLE_ERROR=boot_marker_missing; return 44; }
  transport=$(GUEST_LIFECYCLE_PROBE_TRANSPORT "$probe")
  [[ "$kind" != vm || -z "$transport" || "$transport" == config || "$transport" == none ]] ||
    GUEST_LIFECYCLE_VM_TRANSPORT="$transport"
  # A previous worker may have died after PVE accepted a lifecycle task. Once
  # this probe proves the guest is ready, reconcile that exact persisted task
  # before taking a package baseline or starting any new PVE operation. The
  # helper still requires the task's unique identity, terminal status, no
  # competing task and the matching (or already quiescent) mutation provenance.
  if declare -F PROXMOX_TASK_GUARD_RECONCILE >/dev/null 2>&1; then
    GUEST_LIFECYCLE_TARGET_OPERATION_ID "$target" "$kind" || {
      GUEST_LIFECYCLE_ERROR=package_mutation_operation_ambiguous
      GUEST_LIFECYCLE_SET_FAILURE_CLASS task_guard
      return 44
    }
    if ! PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" "$GUEST_LIFECYCLE_OPERATION_ID" \
      "${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}}" \
      "$GUEST_LIFECYCLE_BOOT_MARKER"; then
      GUEST_LIFECYCLE_ERROR="initial_proxmox_task_reconciliation_unverified:${PROXMOX_TASK_LAST_DIAGNOSTIC:-unspecified}"
      GUEST_LIFECYCLE_SET_FAILURE_CLASS task_guard
      return 44
    fi
  fi
  return 0
}

GUEST_LIFECYCLE_PROBE_OBSERVATION() {
  local probe_output="${1:-}" observation
  observation=$(printf '%s\n' "$probe_output" | awk -F'|' '
    /^UU_GUEST_(UNSAFE|UNKNOWN)\|[[:alnum:]_.-]+\|/ {
      class=$1
      sub(/^UU_GUEST_/, "", class)
      reason=$3
      gsub(/[^[:alnum:]_.:-]/, "_", reason)
      print tolower(class ":" $2 ":" reason)
      exit
    }
  ')
  printf '%s' "${observation:-unverified}"
}

GUEST_LIFECYCLE_PROBE_CLASSIFICATION() {
  local probe_output="${1:-}" classification
  classification=$(awk -F'|' '/^UU_GUEST_PROBE_CLASS\|/ {print $2; exit}' <<< "$probe_output")
  if [[ -z "$classification" ]]; then
    if grep -q '^UU_GUEST_UNSAFE|' <<< "$probe_output"; then classification=unsafe
    elif grep -q '^UU_GUEST_UNKNOWN|' <<< "$probe_output"; then classification=unverified
    elif grep -q '^UU_GUEST_READY|' <<< "$probe_output"; then classification=ready
    else classification=unverified
    fi
  fi
  printf '%s' "$classification"
}

GUEST_LIFECYCLE_PROBE_TRANSPORT() {
  awk -F'|' '/^UU_GUEST_TRANSPORT\|/ {print $2; exit}' <<< "${1:-}"
}

GUEST_LIFECYCLE_PROBE_MARKER() {
  awk -F'|' '/^UU_GUEST_READY\|(systemd|linux-non-systemd|freebsd|windows)\|/ {marker=$3} END {print marker}' <<< "${1:-}"
}

GUEST_LIFECYCLE_SET_FAILURE_CLASS() {
  local classification="${1:-unverified}"
  case "$classification" in
    unsafe) GUEST_LIFECYCLE_FAILURE_CODE=LIFECYCLE_UNSAFE_STATE ;;
    transport|transport_unavailable) GUEST_LIFECYCLE_FAILURE_CODE=LIFECYCLE_TRANSPORT_UNAVAILABLE ;;
    task_guard) GUEST_LIFECYCLE_FAILURE_CODE=LIFECYCLE_TASK_GUARD_BLOCKED ;;
    *) GUEST_LIFECYCLE_FAILURE_CODE=LIFECYCLE_STATE_UNVERIFIED ;;
  esac
}

GUEST_LIFECYCLE_ASSERT_OPERATIONAL() {
  local kind="$1" target="$2" stage="${3:-update}" required_transport="${4:-auto}"
  local probe rc marker observation classification transport
  if declare -F PROXMOX_TASK_TARGET_UNVERIFIED >/dev/null 2>&1 &&
    PROXMOX_TASK_TARGET_UNVERIFIED "$kind" "$target"; then
    GUEST_LIFECYCLE_ERROR="${stage}_proxmox_task_unverified:${PROXMOX_TASK_UNVERIFIED_TARGETS[$kind:$target]}"
    GUEST_LIFECYCLE_SET_FAILURE_CLASS task_guard
    printf '❌ Proxmox task completion is unverified for %s %s; refusing further guest operations.\n' \
      "${kind^^}" "$target" >&2
    return 44
  fi
  if [[ "${GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART:-false}" == true ]]; then
    probe=$(PROXMOX_GUEST_WAIT_READY GUEST_LIFECYCLE_PROBE "$kind" "$target" "$required_transport") || {
      rc=$?
      classification=$(GUEST_LIFECYCLE_PROBE_CLASSIFICATION "$probe")
      GUEST_LIFECYCLE_SET_FAILURE_CLASS "$classification"
      observation=$(GUEST_LIFECYCLE_PROBE_OBSERVATION "$probe")
      GUEST_LIFECYCLE_ERROR="${stage}_probe_failed:$rc;original=${GUEST_LIFECYCLE_ORIGINAL_STATE:-unknown};observed=$observation"
      printf '❌ Guest operational state could not be verified for %s %s (%s).\n' \
        "${kind^^}" "$target" "$GUEST_LIFECYCLE_ERROR" >&2
      return "$rc"
    }
  else
    probe=$(GUEST_LIFECYCLE_PROBE "$kind" "$target" "$required_transport") || {
    rc=$?
    classification=$(GUEST_LIFECYCLE_PROBE_CLASSIFICATION "$probe")
    GUEST_LIFECYCLE_SET_FAILURE_CLASS "$classification"
    observation=$(GUEST_LIFECYCLE_PROBE_OBSERVATION "$probe")
    GUEST_LIFECYCLE_ERROR="${stage}_probe_failed:$rc;original=${GUEST_LIFECYCLE_ORIGINAL_STATE:-unknown};observed=$observation"
    printf '❌ Guest operational state could not be verified for %s %s (%s).\n' "${kind^^}" "$target" "$GUEST_LIFECYCLE_ERROR" >&2
    return "$rc"
    }
  fi
  marker=$(GUEST_LIFECYCLE_PROBE_MARKER "$probe")
  transport=$(GUEST_LIFECYCLE_PROBE_TRANSPORT "$probe")
  [[ "$kind" != vm || -z "$transport" || "$transport" == config || "$transport" == none ]] ||
    GUEST_LIFECYCLE_VM_TRANSPORT="$transport"
  [[ -n "$marker" ]] || {
    GUEST_LIFECYCLE_ERROR="${stage}_boot_marker_unavailable"
    GUEST_LIFECYCLE_SET_FAILURE_CLASS unverified
    return 44
  }
  if [[ "$marker" != "${GUEST_LIFECYCLE_BOOT_MARKER:-}" ]]; then
    if [[ "${GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART:-false}" == true &&
      "${BACKUP:-false}" == true && "${BACKUP_MODE:-snapshot}" == stop ]]; then
      # Proxmox stop-mode backups explicitly shut down and restart a running
      # guest. Adopt the verified post-backup boot identity only after the
      # guest has returned to an operational state.
      GUEST_LIFECYCLE_BOOT_MARKER="$marker"
      GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=false
    else
      GUEST_LIFECYCLE_ERROR="${stage}_boot_identity_changed;original=${GUEST_LIFECYCLE_ORIGINAL_STATE:-unknown};observed=ready_with_new_boot_identity"
      GUEST_LIFECYCLE_SET_FAILURE_CLASS unsafe
      printf '❌ Guest lifecycle changed during %s for %s %s; refusing package mutation.\n' \
        "$stage" "${kind^^}" "$target" >&2
      return 41
    fi
  else
    GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=false
  fi
  if declare -F PROXMOX_TASK_GUARD_RECONCILE >/dev/null 2>&1; then
    GUEST_LIFECYCLE_TARGET_OPERATION_ID "$target" "$kind" || {
      GUEST_LIFECYCLE_ERROR="${stage}_package_mutation_operation_ambiguous"
      GUEST_LIFECYCLE_SET_FAILURE_CLASS task_guard
      return 44
    }
    if ! PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" \
      "$GUEST_LIFECYCLE_OPERATION_ID" \
      "${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}" "$marker"; then
      GUEST_LIFECYCLE_ERROR="${stage}_proxmox_task_reconciliation_unverified:${PROXMOX_TASK_LAST_DIAGNOSTIC:-unspecified}"
      GUEST_LIFECYCLE_SET_FAILURE_CLASS task_guard
      printf '❌ A previous Proxmox task for %s %s is not fully reconciled; refusing further guest operations.\n' \
        "${kind^^}" "$target" >&2
      return 44
    fi
  fi
  return 0
}

GUEST_LIFECYCLE_ABORT_UPDATE() {
  local kind="$1" target="$2" detail="${3:-lifecycle_unverified}"
  local display_kind="$kind"
  [[ "$kind" == lxc ]] && display_kind=LXC
  [[ "$kind" == vm ]] && display_kind=VM
  UPDATE_FAILURE=true
  SAFETY_FAILURE=true
  GUEST_LIFECYCLE_ABORTED_TARGET="$target"
  ERROR_CODE=1
  ID="$target"
  NAME="${display_kind} $target"
  ERROR_MSG="Critical guest lifecycle failure: $detail. No further guest mutation was allowed. Manual intervention is required to verify or restore the guest."
  printf '🛑 Update aborted for safety reasons: %s\n' "$ERROR_MSG" >&2
  GUEST_LIFECYCLE_FAILURE_CODE="${GUEST_LIFECYCLE_FAILURE_CODE:-LIFECYCLE_STATE_UNVERIFIED}"
  RECORD_UPDATE_RESULT "$target" failed 1 "" "" "" "$GUEST_LIFECYCLE_FAILURE_CODE" \
    "$GUEST_LIFECYCLE_ERROR" "$kind" \
    "${UU_API_EXPECTED_TARGET_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}" || true
  ERROR
  return 1
}

GUEST_LIFECYCLE_MUTATION_GUARD() {
  local kind target required_transport="${1:-auto}"
  if [[ "${CCONTAINER:-false}" == true && "${CONTAINER:-}" =~ ^[0-9]+$ ]]; then
    kind=lxc; target="$CONTAINER"
  elif [[ "${CVM:-false}" == true && "${VM:-}" =~ ^[0-9]+$ ]]; then
    kind=vm; target="$VM"
  else
    return 0
  fi
  [[ "${GUEST_LIFECYCLE_KIND:-}" == "$kind" && "${GUEST_LIFECYCLE_TARGET:-}" == "$target" &&
    -n "${GUEST_LIFECYCLE_BOOT_MARKER:-}" ]] || {
      GUEST_LIFECYCLE_ERROR=operation_context_missing
      printf '🛑 Guest lifecycle context is missing for %s %s; refusing mutation.\n' "${kind^^}" "$target" >&2
      GUEST_LIFECYCLE_ABORT_UPDATE "$kind" "$target" "$GUEST_LIFECYCLE_ERROR"
      return 1
    }
  if ! declare -F PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL >/dev/null 2>&1; then
    PROXMOX_GUEST_TEMPLATE_STATE=unknown
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=runtime_unavailable
  fi
  if ! declare -F PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL >/dev/null 2>&1 ||
    ! PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL "$kind" "$target"; then
    if [[ "${PROXMOX_GUEST_TEMPLATE_STATE:-unknown}" == template ]]; then
      GUEST_LIFECYCLE_ERROR="guest_became_template:$kind:$target"
      GUEST_LIFECYCLE_FAILURE_CODE=TEMPLATE_TARGET
    else
      GUEST_LIFECYCLE_ERROR="guest_config_unverified:$kind:$target:${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-runtime_unavailable}"
      GUEST_LIFECYCLE_FAILURE_CODE=PROXMOX_GUEST_CONFIG_UNVERIFIED
    fi
    printf '🛑 Guest configuration for %s %s is no longer verified as an executable guest; refusing package mutation.\n' \
      "${kind^^}" "$target" >&2
    GUEST_LIFECYCLE_ABORT_UPDATE "$kind" "$target" "$GUEST_LIFECYCLE_ERROR"
    return 1
  fi
  if [[ "$required_transport" == auto && "$kind" == vm && -n "${GUEST_LIFECYCLE_VM_TRANSPORT:-}" ]]; then
    required_transport="$GUEST_LIFECYCLE_VM_TRANSPORT"
  fi
  GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$kind" "$target" before_mutation "$required_transport" || {
    GUEST_LIFECYCLE_ABORT_UPDATE "$kind" "$target" "$GUEST_LIFECYCLE_ERROR"
    return 1
  }
  return 0
}

GUEST_LIFECYCLE_MAY_RESTORE_STOPPED() {
  local kind="$1" target="$2" probe rc marker
  [[ "${GUEST_LIFECYCLE_KIND:-}" == "$kind" && "${GUEST_LIFECYCLE_TARGET:-}" == "$target" &&
    "${GUEST_LIFECYCLE_ORIGINAL_STATE:-}" == stopped && "${GUEST_LIFECYCLE_STARTED_BY_JOB:-false}" == true ]] || {
      GUEST_LIFECYCLE_ERROR=restore_not_owned_by_job
      return 1
    }
  probe=$(GUEST_LIFECYCLE_PROBE "$kind" "$target") || { rc=$?; GUEST_LIFECYCLE_ERROR="restore_probe_failed:$rc"; return 1; }
  marker=$(GUEST_LIFECYCLE_PROBE_MARKER "$probe")
  [[ "$marker" == "${GUEST_LIFECYCLE_BOOT_MARKER:-}" ]] || {
    GUEST_LIFECYCLE_ERROR=restore_boot_identity_changed
    return 1
  }
  return 0
}

# All update result writes go through this wrapper.  It keeps the old
# STATUS_MODEL_UPDATE_RESULT contract while making writer failures visible and
# mapping neutral no-op/capability paths to the dedicated exit-10 result.
RECORD_UPDATE_RESULT() {
  local target="$1" status="$2" rc="${3:-0}" result_code="${4:-}" reboot="${5:-}" processed="${6:-}"
  local skip_reason="${7:-}" skip_message="${8:-}" expected_type="${9:-}" expected_node="${10:-}"
  local expected_id="${UU_API_EXPECTED_TARGET_ID:-}" expected_kind="${UU_API_EXPECTED_TARGET_KIND:-}"
  local expected_identity_node="${UU_API_EXPECTED_TARGET_NODE:-}"
  local pending="${UPDATE_PENDING_BEFORE["$target"]-}"
  if [[ "$status" != skipped && "$status" != unsupported ]]; then
    CAPTURE_UPDATE_PENDING_BEFORE "$target"
    pending="${UPDATE_PENDING_BEFORE["$target"]-}"
  else
    # Neutral results must not carry an old package observation as if it were
    # a current update baseline.
    pending=""
    if [[ -z "$skip_reason" ]]; then
      if [[ "$status" == unsupported ]]; then
        skip_reason=UNSUPPORTED_GUEST_OS
        skip_message="Target is unsupported for updates."
      else
        skip_reason=UPDATE_SKIPPED
        skip_message="Update was intentionally skipped."
      fi
    fi
  fi
  if [[ "$status" == success && "${UPDATE_TARGET_OPTIONAL_WARNINGS[$target]-false}" == true &&
    "$pending" =~ ^[0-9]+$ ]]; then
    status=completed_with_warnings
    UPDATE_WARNING=true
    UPDATE_WARNING_REAL=true
  fi
  if [[ "$status" == success && "$pending" == 0 ]]; then
    UPDATE_WARNING=true
  elif [[ "$status" == skipped || "$status" == unsupported ]]; then
    UPDATE_WARNING=true
  elif [[ "$status" == completed_with_warnings ]]; then
    UPDATE_WARNING=true
    UPDATE_WARNING_REAL=true
  fi
  if ! declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
    UPDATE_FAILURE=true
    printf 'Update result writer is unavailable for %s; refusing a successful result.\n' "$target" >&2
    return 1
  fi
  if [[ -z "$expected_type" && "$target" =~ ^[0-9]+$ ]]; then
    if [[ "${CCONTAINER:-false}" == true && "${CONTAINER:-}" == "$target" ]]; then
      expected_type=lxc
    elif [[ "${CVM:-false}" == true && "${VM:-}" == "$target" ]]; then
      expected_type=vm
    elif [[ "${UU_SELECTED_GUEST_DISPATCH_VALIDATED:-false}" == true ]] &&
      declare -F UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS >/dev/null 2>&1; then
      if UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS "$target" lxc; then expected_type=lxc
      elif UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS "$target" vm; then expected_type=vm
      fi
    fi
  fi
  [[ -n "$expected_node" ]] ||
    expected_node="${expected_identity_node:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}"
  if [[ "$target" =~ ^[0-9]+$ && -n "$expected_type" ]]; then
    if [[ -n "$expected_id" && "$expected_id" != "$target" &&
      "$expected_id" != "guest:$target" && "$expected_id" != "host:$expected_node" ]]; then
      printf 'Update result identity conflicts with the selected target context.\n' >&2
      UPDATE_FAILURE=true
      return 46
    fi
    if [[ -n "$expected_kind" && "$expected_kind" != "$expected_type" &&
      ! ( "$expected_id" == "host:$expected_node" && "$expected_kind" == host ) ]]; then
      printf 'Update result type conflicts with the selected target context.\n' >&2
      UPDATE_FAILURE=true
      return 46
    fi
    # A selected-guest worker carries the controller's host identity so its
    # initial `host` entry point is verified. Per-guest result records must
    # instead be bound to the exact selected numeric target and kind.
    expected_id="$target"
    expected_kind="$expected_type"
  fi
  if [[ -z "$expected_id" && -n "$expected_type" ]]; then expected_id="$target"; fi
  if [[ -z "$expected_kind" && -n "$expected_type" ]]; then expected_kind="$expected_type"; fi
  if [[ -z "$expected_identity_node" && -n "$expected_node" && -n "$expected_kind" ]]; then
    expected_identity_node="$expected_node"
  fi
  if [[ -n "$pending" ]]; then
    UU_API_EXPECTED_TARGET_ID="$expected_id" UU_API_EXPECTED_TARGET_KIND="$expected_kind" \
      UU_API_EXPECTED_TARGET_NODE="$expected_identity_node" \
      STATUS_MODEL_UPDATE_RESULT "$target" "$status" "$rc" "$result_code" "$reboot" "$processed" "$pending" "$skip_reason" "$skip_message"
  else
    UU_API_EXPECTED_TARGET_ID="$expected_id" UU_API_EXPECTED_TARGET_KIND="$expected_kind" \
      UU_API_EXPECTED_TARGET_NODE="$expected_identity_node" \
      STATUS_MODEL_UPDATE_RESULT "$target" "$status" "$rc" "$result_code" "$reboot" "$processed" "" "$skip_reason" "$skip_message"
  fi
  local result_rc=$?
  if [[ "$result_rc" -ne 0 ]]; then
    UPDATE_FAILURE=true
    printf 'Could not record update result for %s.\n' "$target" >&2
    return "$result_rc"
  fi
  UPDATE_RESULT_RECORDED=true
  UPDATE_RESULT_TARGET="$target"
  return 0
}

MARK_OPTIONAL_PROTECTION_WARNING() {
  local target="$1"
  [[ -n "$target" ]] || return 2
  UPDATE_TARGET_OPTIONAL_WARNINGS["$target"]=true
  UPDATE_WARNING=true
  UPDATE_WARNING_REAL=true
}

LOG_OPTIONAL_PROTECTION_DIAGNOSTIC() {
  OPTIONAL_PROTECTION_DIAGNOSTICS+=("$1")
}

OPTIONAL_PROTECTION_FAILURE() {
  local target="$1" kind="$2" reason="$3" display_kind="$2"
  case "$kind" in lxc) display_kind=LXC ;; vm) display_kind=VM ;; esac
  LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "OPTIONAL_PROTECTION_FAILED target=$kind:$target reason=$reason"
  if [[ "${EXIT_ON_ERROR:-true}" == false ]]; then
    MARK_OPTIONAL_PROTECTION_WARNING "$target" || return 1
    echo -e "⏩${OR:-} Continue after errors is enabled; continuing after the optional protection error for $display_kind $target.${CL:-}"
    return 0
  fi
  echo -e "❌${RD:-} Continue after errors is disabled; update aborted for $display_kind $target.${CL:-}"
  return 1
}

SNAPSHOT_OUTPUT_IS_UNSUPPORTED() {
  grep -Eqi 'snapshot feature is not available|snapshot[^[:alnum:]]*(feature )?(is )?(not available|unsupported|not supported)|not supported[^[:alnum:]]*snapshot' <<< "${1:-}"
}

PROXMOX_USER_DIAGNOSTIC() {
  local output="${1:-}"
  if declare -F PROXMOX_FILTER_TASK_OUTPUT >/dev/null 2>&1; then
    printf '%s\n' "$output" | PROXMOX_FILTER_TASK_OUTPUT
  else
    printf '%s\n' "$output"
  fi | tr '\r\n' ' ' | cut -c1-300
}

LXC_BACKUP_EXCLUDED_MOUNTPOINT_NOTICE() {
  local target="$1"
  # Proxmox excludes bind/device mount points, and volume mount points unless
  # their config explicitly sets backup=1. Never copy those paths ourselves.
  if pct config "$target" 2>/dev/null | awk -F': ' '
    /^mp[0-9]+:[[:space:]]*/ {
      specification=$2
      source=specification
      sub(/,.*/, "", source)
      if (source ~ /^\// || ("," specification ",") !~ /,backup=1,/) excluded=1
    }
    END { exit excluded ? 0 : 1 }
  '; then
    printf 'ℹ Proxmox will exclude one or more LXC mount points from this backup; bind/device mounts are not copied separately.\n'
  fi
}

CLEAN_OLD_SNAPSHOTS() {
  local kind="$1" target="$2" keep="$3" command listing listing_rc list snapshot delete_rc detail
  local cleanup_failed=false
  case "$kind" in
    lxc) command=pct ;;
    vm) command=qm ;;
    *) return 2 ;;
  esac

  if listing=$("$command" listsnapshot "$target" 2>&1); then
    list=$(printf '%s\n' "$listing" | sed -n 's/^.*Update\s*\(\S*\).*$/\1/p' | head -n -"$keep")
    for snapshot in $list; do
      if RUN_PROXMOX_COMMAND "$command" delsnapshot "$target" "Update$snapshot"; then
        :
      else
        delete_rc=$?
        LOG_OPTIONAL_PROTECTION_DIAGNOSTIC \
          "SNAPSHOT_DELETE_FAILED target=$kind:$target snapshot=Update$snapshot exit_code=$delete_rc"
        printf '⚠ Could not delete old snapshot Update%s for %s %s (exit code %s).\n' \
          "$snapshot" "${kind^^}" "$target" "$delete_rc" >&2
        if declare -F PROXMOX_TASK_TARGET_UNVERIFIED >/dev/null 2>&1 &&
          PROXMOX_TASK_TARGET_UNVERIFIED "$kind" "$target"; then
          printf 'Proxmox task completion is unverified; no further snapshot cleanup will be attempted for %s %s.\n' \
            "${kind^^}" "$target" >&2
          return 1
        fi
        cleanup_failed=true
      fi
    done
    if [[ "$cleanup_failed" == true ]]; then
      echo -e "⚠${OR:-} Old snapshot cleanup completed with errors${CL:-}"
      OPTIONAL_PROTECTION_FAILURE "$target" "$kind" snapshot_cleanup_failed || return 1
    else
      echo -e "✅${GN:-} Done${CL:-}"
    fi
  else
    listing_rc=$?
    detail=$(PROXMOX_USER_DIAGNOSTIC "$listing")
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC \
      "SNAPSHOT_LIST_FAILED target=$kind:$target exit_code=$listing_rc output=${detail:-no diagnostic output}"
    printf '⚠ Could not list old snapshots for %s %s (exit code %s)%s.\n' \
      "${kind^^}" "$target" "$listing_rc" "${detail:+: $detail}" >&2
  fi
  return 0
}

GUEST_PROTECTION_TARGET_GUARD() {
  local kind="$1" target="$2" expected_kind=container owner_node local_node
  [[ "$target" =~ ^[0-9]{1,9}$ && ( "$kind" == lxc || "$kind" == vm ) ]] || return 46
  declare -F cluster_target_resolve >/dev/null 2>&1 || return 46
  cluster_target_resolve "$target" || return 46
  [[ "$kind" != vm ]] || expected_kind=vm
  [[ "$CLUSTER_TARGET_KIND" == "$expected_kind" && -n "$CLUSTER_TARGET_NODE" ]] || return 46
  if [[ -n "${UU_API_EXPECTED_TARGET_NODE:-}" &&
    "${UU_API_EXPECTED_TARGET_NODE,,}" != "${CLUSTER_TARGET_NODE,,}" ]]; then
    return 46
  fi
  owner_node="$CLUSTER_TARGET_NODE"
  local_node=$(cluster_target_local_node 2>/dev/null) || return 46
  [[ -n "$local_node" && "${owner_node,,}" == "${local_node,,}" ]] || return 46
  [[ "${GUEST_LIFECYCLE_TARGET:-}" == "$target" &&
    "${GUEST_LIFECYCLE_KIND:-}" == "$kind" ]] || return 46
  GUEST_LIFECYCLE_MUTATION_GUARD || return 41
}

RUN_AUTHORIZED_VZDUMP() {
  local kind="$1" target="$2" storage="$3" mode="$4" expected_kind guest_status owner_node local_node
  local -a vzdump_args=()
  # Final authorization guard: every actual vzdump call must pass this
  # identity/authorization check, irrespective of how its caller was reached.
  [[ "${BACKUP:-false}" == true ]] || {
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=backup_not_authorized"
    return 64
  }
  [[ "$target" =~ ^[0-9]{1,9}$ && ( "$kind" == lxc || "$kind" == vm ) ]] || return 46
  case "$mode" in snapshot|suspend|stop) ;; *) return 64 ;; esac
  declare -F PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL >/dev/null 2>&1 || return 46
  PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL "$kind" "$target" || {
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-template_or_unverified}"
    printf 'Backup was not started for %s %s because its current Proxmox configuration is not verified as an executable guest.\n' \
      "${kind^^}" "$target" >&2
    return 46
  }
  declare -F cluster_target_resolve >/dev/null 2>&1 || return 46
  cluster_target_resolve "$target" || return 46
  expected_kind=container
  [[ "$kind" != vm ]] || expected_kind=vm
  [[ "$CLUSTER_TARGET_KIND" == "$expected_kind" && -n "$CLUSTER_TARGET_NODE" ]] || return 46
  if [[ -n "${UU_API_EXPECTED_TARGET_NODE:-}" &&
    "${UU_API_EXPECTED_TARGET_NODE,,}" != "${CLUSTER_TARGET_NODE,,}" ]]; then
    return 46
  fi
  owner_node="$CLUSTER_TARGET_NODE"
  local_node=$(cluster_target_local_node 2>/dev/null) || return 46
  [[ -n "$local_node" && "${owner_node,,}" == "${local_node,,}" ]] || return 46
  case "$kind" in
    lxc) guest_status=$(timeout 10 pct status "$target" 2>/dev/null) || return 1 ;;
    vm) guest_status=$(timeout 10 qm status "$target" 2>/dev/null) || return 1 ;;
  esac
  [[ "$guest_status" == "status: running" ]] || return 1
  declare -F GUEST_LIFECYCLE_MUTATION_GUARD >/dev/null 2>&1 || return 46
  [[ "${GUEST_LIFECYCLE_TARGET:-}" == "$target" && "${GUEST_LIFECYCLE_KIND:-}" == "$kind" ]] || return 46
  GUEST_LIFECYCLE_MUTATION_GUARD || return 41
  # A stop-mode vzdump stops and restarts the running guest. That includes a
  # guest that was initially stopped but was started by this update job.
  # Accept a changed boot identity only for those two verified lifecycle
  # contexts; the post-action readiness probe and operation-bound PVE task
  # reconciliation below remain mandatory before any package mutation.
  if [[ "$mode" == stop ]]; then
    case "${GUEST_LIFECYCLE_ORIGINAL_STATE:-unknown}:${GUEST_LIFECYCLE_STARTED_BY_JOB:-false}" in
      running:false|stopped:true) GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=true ;;
    esac
  fi
  vzdump_args=(vzdump "$target" --mode "$mode")
  [[ "$kind" != lxc ]] || vzdump_args+=(--notes-template "{{guestname}} - Ultimate-Updater")
  vzdump_args+=(--storage "$storage" --compress zstd)
  PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL "$kind" "$target" || {
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=guest_configuration_changed"
    return 46
  }
  RUN_PROXMOX_COMMAND "${vzdump_args[@]}"
}

RUN_CONFIGURED_GUEST_BACKUP() {
  local kind="$1" target="$2" storage mode backup_rc display_kind="$1"
  case "$kind" in lxc) display_kind=LXC ;; vm) display_kind=VM ;; esac
  # BACKUP is the sole authorization for every vzdump invocation. Keep this
  # guard immediately adjacent to the command so legacy settings or future
  # callers cannot silently turn another protection option into a backup.
  if [[ "${BACKUP:-false}" != true ]]; then
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=backup_not_authorized"
    printf 'Backup was not started for %s %s because Create backups is disabled.\n' "$display_kind" "$target" >&2
    return 64
  fi
  if [[ ! "$target" =~ ^[0-9]{1,9}$ || ( "$kind" != lxc && "$kind" != vm ) ]]; then
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=invalid_target"
    printf 'Backup was not started: guest identity is invalid.\n' >&2
    return 46
  fi
  mode=${BACKUP_MODE:-snapshot}
  case "$mode" in snapshot|suspend|stop) ;; *)
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=invalid_backup_mode"
    printf 'Backup was not started for %s %s: unsupported backup mode.\n' "$display_kind" "$target" >&2
    return 64
    ;;
  esac
  if ! declare -F cluster_target_resolve >/dev/null 2>&1 ||
    ! cluster_target_resolve "$target" ||
    { [[ "$kind" == lxc && "$CLUSTER_TARGET_KIND" != container ]] ||
      [[ "$kind" == vm && "$CLUSTER_TARGET_KIND" != vm ]]; }; then
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=identity_unverified"
    printf 'Backup was not started for %s %s: canonical guest identity could not be verified.\n' \
      "$display_kind" "$target" >&2
    return 46
  fi
  if [[ -n "${UU_API_EXPECTED_TARGET_NODE:-}" &&
    "${UU_API_EXPECTED_TARGET_NODE,,}" != "${CLUSTER_TARGET_NODE,,}" ]]; then
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=node_identity_mismatch"
    printf 'Backup was not started for %s %s: the canonical node identity changed.\n' "$display_kind" "$target" >&2
    return 46
  fi
  local owner_node="$CLUSTER_TARGET_NODE" local_node=""
  local_node=$(cluster_target_local_node 2>/dev/null) || {
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=local_node_unresolved"
    printf 'Backup was not started for %s %s: the executing Proxmox node could not be verified.\n' \
      "$display_kind" "$target" >&2
    return 46
  }
  if [[ "${owner_node,,}" != "${local_node,,}" ]]; then
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=wrong_owner_node"
    printf 'Backup was not started for %s %s: this is not the guest owner node.\n' "$display_kind" "$target" >&2
    return 46
  fi
  local guest_status
  case "$kind" in
    lxc) guest_status=$(timeout 10 pct status "$target" 2>/dev/null) || guest_status="" ;;
    vm) guest_status=$(timeout 10 qm status "$target" 2>/dev/null) || guest_status="" ;;
  esac
  if [[ "$guest_status" != "status: running" ]]; then
    LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "VZDUMP_BLOCKED target=$kind:$target reason=guest_not_running"
    printf 'Backup was not started for %s %s: the guest is not confirmed running.\n' "$display_kind" "$target" >&2
    return 1
  fi
  if ! storage=$(GET_BACKUP_STORAGE); then
    OPTIONAL_PROTECTION_FAILURE "$target" "$kind" backup_storage_unavailable || return 1
    return 0
  fi
  if [[ "$mode" == stop ]]; then
    echo -e "💾${OR:-} Creating backup for $display_kind $target (stop mode)${CL:-}"
    echo -e "⚠${OR:-} Guest will be temporarily shut down${CL:-}"
  elif [[ "$mode" == suspend ]]; then
    echo -e "💾${OR:-} Creating backup for $display_kind $target (suspend mode)${CL:-}"
    echo -e "⚠${OR:-} Guest may be temporarily suspended${CL:-}"
  else
    echo -e "💾${OR:-} Creating backup for $display_kind $target (snapshot mode)${CL:-}"
    echo -e "ℹ${OR:-} Backup downtime depends on guest type and Proxmox storage behavior${CL:-}"
  fi
  if [[ "$kind" == lxc ]]; then
    if RUN_AUTHORIZED_VZDUMP "$kind" "$target" "$storage" "$mode"; then
      echo -e "✅${GN:-} Backup created for LXC $target.${CL:-}"
      return 0
    else
      backup_rc=$?
    fi
  else
    if RUN_AUTHORIZED_VZDUMP "$kind" "$target" "$storage" "$mode"; then
      echo -e "✅${GN:-} Backup created for VM $target.${CL:-}"
      return 0
    else
      backup_rc=$?
    fi
  fi
  LOG_OPTIONAL_PROTECTION_DIAGNOSTIC "BACKUP_FAILED target=$kind:$target exit_code=$backup_rc"
  echo -e "❌${RD:-} Backup failed for $display_kind $target (exit code $backup_rc).${CL:-}" >&2
  OPTIONAL_PROTECTION_FAILURE "$target" "$kind" "backup_failed_exit_${backup_rc}" || return 1
  return 0
}

# Record a deliberate, current skip without reading a historical package
# count.  This is used for explicit targets that have no usable transport or
# are disabled by policy; it must never manufacture a pending_before value.
RECORD_INTENTIONAL_SKIP() {
  local target="$1" status="${2:-skipped}" reason="${3:-UPDATE_SKIPPED}"
  local message="${4:-Update was intentionally skipped.}" result_rc
  if [[ "$status" != skipped && "$status" != unsupported ]]; then
    UPDATE_FAILURE=true
    printf 'Invalid intentional update status for %s: %s\n' "$target" "$status" >&2
    return 1
  fi
  if ! declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
    UPDATE_FAILURE=true
    printf 'Update result writer is unavailable for %s; refusing a successful result.\n' "$target" >&2
    return 1
  fi
  STATUS_MODEL_UPDATE_RESULT "$target" "$status" "$UPDATE_WARNING_RC" "" "" "" "" "$reason" "$message"
  result_rc=$?
  if [[ "$result_rc" -ne 0 ]]; then
    UPDATE_FAILURE=true
    printf 'Could not record update result for %s.\n' "$target" >&2
    return "$result_rc"
  fi
  UPDATE_WARNING=true
  UPDATE_RESULT_RECORDED=true
  UPDATE_RESULT_TARGET="$target"
  return 0
}

# Return success when the target has been handled (template skip or a
# fail-closed configuration error), and 1 only when it is a normal guest.
UPDATE_GUEST_TEMPLATE_PREFLIGHT() {
  local target="$1" kind="$2" result message node
  if declare -F PROXMOX_GUEST_TEMPLATE_CLASSIFY >/dev/null 2>&1; then
    PROXMOX_GUEST_TEMPLATE_CLASSIFY "$kind" "$target"
    result=$?
  else
    PROXMOX_GUEST_TEMPLATE_STATE=unknown
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=runtime_unavailable
    result=46
  fi
  case "$result" in
    0) return 1 ;;
    10)
      printf '⏩ %s %s is a Proxmox template; skipping update.\n\n' "${kind^^}" "$target"
      RECORD_INTENTIONAL_SKIP "$target" skipped TEMPLATE_TARGET \
        "Proxmox templates are not executable update targets." || true
      [[ "${SINGLE_UPDATE:-false}" != true ]] || SINGLE_TARGET_EXECUTED=true
      return 0
      ;;
    *)
      message="Could not verify whether ${kind^^} $target is an executable Proxmox guest (${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-unknown configuration error})."
      printf '❌ %s No lifecycle or package operation was started.\n' "$message" >&2
      UPDATE_FAILURE=true
      node="${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}"
      if declare -F STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
        UU_API_EXPECTED_TARGET_ID="$target" UU_API_EXPECTED_TARGET_KIND="$kind" \
          UU_API_EXPECTED_TARGET_NODE="$node" \
          STATUS_MODEL_UPDATE_RESULT "$target" failed 46 PROXMOX_GUEST_CONFIG_UNVERIFIED \
            "" "" "" PROXMOX_GUEST_CONFIG_UNVERIFIED "$message" || UPDATE_FAILURE=true
        UPDATE_RESULT_RECORDED=true
        UPDATE_RESULT_TARGET="$target"
      fi
      return 0
      ;;
  esac
}

# Read-only capability gate.  It may inspect Proxmox configuration and the
# last authoritative status record, but it must not contact a guest or change
# lifecycle state.  Return 21 for a known unsupported/no-op path and 1 for a
# capability read failure.
UPDATE_TARGET_CAPABILITY_PRECHECK() {
  local target="$1" kind="$2" config ostype status_file
  if [[ "$kind" == lxc ]]; then
    config=$(pct config "$target" 2>/dev/null) || return 1
    ostype=$(printf '%s\n' "$config" | awk '/^ostype/ {print tolower($2); exit}')
    [[ -n "$ostype" ]] || return 1
    case "$ostype" in
      debian|ubuntu|devuan|fedora|archlinux|alpine|centos) ;;
      *) return 21 ;;
    esac
  elif [[ "$kind" == vm ]]; then
    config=$(qm config "$target" 2>/dev/null) || return 1
    ostype=$(printf '%s\n' "$config" | awk -F': ' '$1 == "ostype" {print tolower($2); exit}')
    [[ -n "$ostype" ]] || return 1
    if [[ "$ostype" =~ ^win ]] && [[ "${WINDOWS_UPDATE_ENABLED:-false}" != true ]]; then
      return 21
    fi
    status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
    if [[ -r "$status_file" ]]; then
      if python3 - "$status_file" "$target" <<'PY'
import json
import sys

path, wanted = sys.argv[1:]
try:
    payload = json.load(open(path, encoding="utf-8"))
except (OSError, ValueError, TypeError):
    raise SystemExit(0)
for item in payload.get("targets", []):
    if not isinstance(item, dict) or str(item.get("id")) != wanted:
        continue
    code = item.get("error", {}).get("code") if isinstance(item.get("error"), dict) else None
    if item.get("check_status") == "unsupported" or code in {
        "UNSUPPORTED_OS", "UNSUPPORTED_GUEST_OS", "NO_SUPPORTED_TRANSPORT"
    }:
        raise SystemExit(21)
raise SystemExit(0)
PY
      then :; else return 21; fi
    fi
  else
    return 1
  fi
  return 0
}

UPDATE_TARGET_CAPABILITY_GUARD() {
  local target="$1" kind="$2" capability_rc
  UPDATE_TARGET_CAPABILITY_PRECHECK "$target" "$kind"
  capability_rc=$?
  case "$capability_rc" in
    0) return 0 ;;
    21) RECORD_INTENTIONAL_SKIP "$target" unsupported UNSUPPORTED_GUEST_OS "Target is unsupported for updates." || true; return 21 ;;
    *) RECORD_UPDATE_RESULT "$target" failed "$capability_rc" || true; return 1 ;;
  esac
}
CLUSTER_TARGET_FILE="${CLUSTER_TARGET_FILE:-$LOCAL_FILES/cluster-target.sh}"
if [[ -f "$CLUSTER_TARGET_FILE" ]]; then
  # shellcheck disable=SC1090,SC1091
  . "$CLUSTER_TARGET_FILE"
fi
STATUS_MODEL_SCRIPT="${UU_STATUS_MODEL_SCRIPT:-$LOCAL_FILES/status-model.sh}"
if [[ -f "$STATUS_MODEL_SCRIPT" ]]; then
  # shellcheck disable=SC1090,SC1091
  . "$STATUS_MODEL_SCRIPT"
fi

API_UPDATE_TARGET_IDENTITY_GUARD() {
  [[ "${UU_API_ACTION:-}" == update ]] || return 0
  local target="$1" kind="$2" expected_id="${UU_API_EXPECTED_TARGET_ID:-}"
  local expected_kind="${UU_API_EXPECTED_TARGET_KIND:-}" expected_node="${UU_API_EXPECTED_TARGET_NODE:-}"
  local expected_local="${UU_API_EXPECTED_TARGET_LOCAL:-remote}"
  if [[ "$kind" != host && "$target" =~ ^[0-9]+$ &&
    "${UU_SELECTED_GUEST_DISPATCH_VALIDATED:-false}" == true ]]; then
    if [[ -n "$expected_id" && "$expected_id" != "$target" &&
      "$expected_id" != "guest:$target" && "$expected_id" != "host:$expected_node" ]]; then
      printf 'API_TARGET_IDENTITY_MISMATCH: selected guest conflicts with the expected target identity.\n' >&2
      return 46
    fi
    if [[ -n "$expected_kind" && "$expected_kind" != "$kind" &&
      ! ( "$expected_id" == "host:$expected_node" && "$expected_kind" == host ) ]]; then
      printf 'API_TARGET_IDENTITY_MISMATCH: selected guest conflicts with the expected target type.\n' >&2
      return 46
    fi
    [[ "$expected_local" == remote ]] || {
      printf 'API_TARGET_IDENTITY_MISMATCH: selected guest locality is not remote.\n' >&2
      return 46
    }
    UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS "$target" "$kind" || {
      printf 'API_TARGET_IDENTITY_MISMATCH: target is outside the validated remote guest selection.\n' >&2
      return 46
    }
    [[ -n "$expected_node" ]] || {
      printf 'API_TARGET_IDENTITY_MISMATCH: selected remote guest owner is missing.\n' >&2
      return 46
    }
    expected_id="$target"
    expected_kind="$kind"
    expected_local=remote
  fi
  if [[ -z "$expected_id" && "${UU_SELECTED_GUEST_DISPATCH_VALIDATED:-false}" == true ]] &&
    declare -F UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS >/dev/null 2>&1; then
    [[ "$kind" == host ]] && {
      printf 'API_TARGET_IDENTITY_MISMATCH: remote host identity is missing.\n' >&2
      return 46
    }
    UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS "$target" "$kind" || return 46
    expected_id="$target"
    expected_kind="$kind"
    expected_local=remote
  fi
  [[ -n "$expected_id" ]] || {
    printf 'API_TARGET_IDENTITY_MISMATCH: expected target identity is missing.\n' >&2
    return 46
  }
  if [[ "$kind" == host ]]; then
    [[ "$expected_id" == "host:$(hostname -s 2>/dev/null || hostname)" ||
      "$expected_id" == "host:${HOSTNAME%%.*}" ]] || return 46
    [[ "${UU_API_EXPECTED_TARGET_NODE:-}" == "${HOSTNAME%%.*}" ||
      "${UU_API_EXPECTED_TARGET_NODE:-}" == "$(hostname -s 2>/dev/null || hostname)" ]] || return 46
    return 0
  fi
  [[ "$expected_id" == "$target" || "$expected_id" == "guest:$target" ]] || return 46
  [[ -z "$expected_kind" || "$expected_kind" == "$kind" ]] || return 46
  if ! declare -f cluster_target_api_identity_matches >/dev/null 2>&1; then
    printf 'API_TARGET_IDENTITY_MISMATCH: current Proxmox identity cannot be verified.\n' >&2
    return 46
  fi
  cluster_target_api_identity_matches "$target" "$kind" "$expected_node" "$expected_local"
}

MARK_PACKAGE_DATA_INVALIDATED() {
  local target_id="$1" target_type="${2:-}" target_node="${3:-}" operation_id="${4:-${UU_PACKAGE_MUTATION_OPERATION_ID:-}}" key
  [[ -n "$target_id" && -n "$target_type" ]] || {
    printf 'Package freshness invalidation requires a complete target identity.\n' >&2
    return 46
  }
  if [[ "$target_type" != external && -z "$target_node" ]]; then
    target_node="${UU_API_EXPECTED_TARGET_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}}"
  fi
  if [[ "$target_type" == lxc || "$target_type" == vm ]]; then
    # Numeric guest IDs are not an identity by themselves.  Direct CLI,
    # WebUI, scheduler, and API update paths all need the current Proxmox
    # inventory before the status-model mutation reservation is created.
    declare -f cluster_target_resolve >/dev/null 2>&1 || {
      printf 'Package freshness invalidation rejected: Proxmox identity resolver is unavailable.\n' >&2
      return 46
    }
    { [[ -n "${UU_CLUSTER_RESOURCES_JSON:-}" ]] || command -v pvesh >/dev/null 2>&1; } || {
      printf 'Package freshness invalidation rejected: current Proxmox inventory is unavailable.\n' >&2
      return 46
    }
    cluster_target_resolve "$target_id" || {
      printf 'Package freshness invalidation rejected: target identity is unavailable for %s.\n' "$target_id" >&2
      return 46
    }
    [[ "$target_type" == lxc && "$CLUSTER_TARGET_KIND" == container ||
      "$target_type" == vm && "$CLUSTER_TARGET_KIND" == vm ]] || {
      printf 'Package freshness invalidation rejected: target type changed for %s.\n' "$target_id" >&2
      return 46
    }
    if declare -F STATUS_MODEL_RECONCILE_GUEST_OWNER >/dev/null 2>&1 &&
      ! STATUS_MODEL_RECONCILE_GUEST_OWNER "$target_id" "$target_type" "$CLUSTER_TARGET_NODE"; then
      printf 'Package freshness invalidation rejected: current owner could not be safely reconciled for %s (%s).\n' \
        "$target_id" "${STATUS_MODEL_LAST_OWNER_RECONCILIATION:-owner_unverified}" >&2
      return 46
    fi
    if [[ -n "${UU_API_EXPECTED_TARGET_NODE:-}" &&
      "${UU_API_EXPECTED_TARGET_NODE,,}" != "${CLUSTER_TARGET_NODE,,}" ]]; then
      printf 'Package freshness invalidation rejected: target node changed for %s.\n' "$target_id" >&2
      return 46
    fi
    if [[ "${UU_API_EXPECTED_TARGET_LOCAL:-remote}" == true ||
      "${UU_API_EXPECTED_TARGET_LOCAL:-remote}" == false ]] &&
      [[ "${UU_API_EXPECTED_TARGET_LOCAL}" != "$CLUSTER_TARGET_LOCAL" ]]; then
      printf 'Package freshness invalidation rejected: target locality changed for %s.\n' "$target_id" >&2
      return 46
    fi
    target_node="$CLUSTER_TARGET_NODE"
  fi
  key="$target_id|$target_type|$target_node"
  [[ -n "${PACKAGE_MUTATION_KEYS[$key]+set}" ]] && return 0
  declare -p PACKAGE_MUTATION_OPERATIONS >/dev/null 2>&1 || declare -gA PACKAGE_MUTATION_OPERATIONS=()
  [[ -n "$operation_id" ]] || operation_id=$(STATUS_MODEL_NEW_OPERATION_ID) || return 1
  declare -f STATUS_MODEL_INVALIDATE_PACKAGE_DATA >/dev/null 2>&1 || {
    printf 'Package freshness invalidation is unavailable; update aborted.\n' >&2
    return 1
  }
  if STATUS_MODEL_INVALIDATE_PACKAGE_DATA "$target_id" "$target_type" "$target_node" "$operation_id"; then
    PACKAGE_MUTATION_KEYS["$key"]=1
    PACKAGE_MUTATION_OPERATIONS["$key"]="$operation_id"
    PACKAGE_MUTATION_TARGETS+=("$target_id|$target_type|$target_node")
    UPDATE_PENDING_BEFORE_OPERATION_ID["$target_id"]="$operation_id"
    return 0
  fi
  printf 'Package freshness for target %s (%s/%s) could not be invalidated; update aborted.\n' \
    "$target_id" "$target_type" "$target_node" >&2
  return 1
}

REQUIRE_PACKAGE_DATA_INVALIDATION() {
  declare -f MARK_PACKAGE_DATA_INVALIDATED >/dev/null 2>&1 || {
    printf 'Package freshness invalidation is unavailable; update aborted.\n' >&2
    UPDATE_FAILURE=true
    return 1
  }
  return 0
}

MARK_PACKAGE_DATA_MUTATION_COMPLETE() {
  local target_id="$1" target_type="${2:-}" target_node="${3:-}" operation_id="${4:-${UU_PACKAGE_MUTATION_OPERATION_ID:-}}"
  [[ -n "$target_id" && -n "$target_type" ]] || return 2
  if [[ "$target_type" != external && -z "$target_node" ]]; then
    target_node="${UU_API_EXPECTED_TARGET_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}}"
  fi
  local key="$target_id|$target_type|$target_node"
  if declare -F PROXMOX_TASK_TARGET_UNVERIFIED >/dev/null 2>&1 &&
    [[ "$target_type" == lxc || "$target_type" == vm ]] &&
    PROXMOX_TASK_TARGET_UNVERIFIED "$target_type" "$target_id"; then
    UPDATE_FAILURE=true
    SAFETY_FAILURE=true
    printf 'Package mutation reservation retained for %s %s: Proxmox task completion is unverified (%s).\n' \
      "${target_type^^}" "$target_id" "${PROXMOX_TASK_UNVERIFIED_TARGETS[$target_type:$target_id]}" >&2
    return 1
  fi
  declare -p PACKAGE_MUTATION_OPERATIONS >/dev/null 2>&1 || declare -gA PACKAGE_MUTATION_OPERATIONS=()
  if [[ -z "$operation_id" && -n "${PACKAGE_MUTATION_OPERATIONS[$key]+set}" ]]; then
    operation_id="${PACKAGE_MUTATION_OPERATIONS[$key]}"
  fi
  declare -f STATUS_MODEL_COMPLETE_PACKAGE_MUTATION >/dev/null 2>&1 || return 1
  if STATUS_MODEL_COMPLETE_PACKAGE_MUTATION "$target_id" "$target_type" "$target_node" "$operation_id"; then
    unset 'PACKAGE_MUTATION_OPERATIONS[$key]'
    return 0
  fi
  return $?
}

# shellcheck disable=SC2329
CLEAR_PACKAGE_MUTATION_RESERVATIONS() {
  local entry target_id target_type target_node key
  for entry in "${PACKAGE_MUTATION_TARGETS[@]}"; do
    IFS='|' read -r target_id target_type target_node <<< "$entry"
    key="$target_type:$target_id"
    if [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$key]-}" ||
      "${UPDATE_ACTIVE_APT_MUTATION_KEY:-}" == "$key" ]]; then
      printf 'Package mutation reservation retained for %s: command completion is not proven.\n' \
        "$key" >&2
      continue
    fi
    MARK_PACKAGE_DATA_MUTATION_COMPLETE "$target_id" "$target_type" "$target_node" || true
  done
}

INTERNAL_SSH_FILE="${INTERNAL_SSH_FILE:-$LOCAL_FILES/internal-ssh.sh}"
if [[ -f "$INTERNAL_SSH_FILE" ]]; then
  # shellcheck disable=SC1090
  . "$INTERNAL_SSH_FILE"
else
  INTERNAL_SSH_ARGS=()
  INTERNAL_SSH_USE_IDENTITY() { :; }
  INTERNAL_SSH_RESOLVE_NODE() { INTERNAL_SSH_HOST="$2"; INTERNAL_SSH_USER=root; INTERNAL_SSH_PORT="${3:-22}"; }
  INTERNAL_SSH_RESOLVE_VM() { INTERNAL_SSH_HOST="$2"; INTERNAL_SSH_USER="$3"; INTERNAL_SSH_PORT="${4:-22}"; }
fi
ssh() { command ssh "${INTERNAL_SSH_ARGS[@]}" "$@"; }
scp() { command scp "${INTERNAL_SSH_ARGS[@]}" "$@"; }
WINDOWS_UPDATE_FILE="${WINDOWS_UPDATE_FILE:-$LOCAL_FILES/windows-update.sh}"
if [[ -f "$WINDOWS_UPDATE_FILE" ]]; then
  # shellcheck disable=SC1090
  . "$WINDOWS_UPDATE_FILE"
fi
if [[ -f "$LOCAL_FILES/status-model.sh" ]]; then
  # shellcheck disable=SC1090,SC1091
  . "$LOCAL_FILES/status-model.sh"
fi
INSTALLED_BRANCH=$(awk -F'"' '/^USED_BRANCH=/ {print $2}' "$CONFIG_FILE")
case "$INSTALLED_BRANCH" in
  master|beta|develop) ;;
  *) INSTALLED_BRANCH=master ;;
esac
BUILD_METADATA_FILE="${UU_BUILD_METADATA_FILE:-$LOCAL_FILES/build-metadata}"
INSTALLED_COMMIT=""
INSTALLED_TAG=""
INSTALLED_VERSION="$VERSION"
INSTALLED_BETA=""
if [[ -r "$BUILD_METADATA_FILE" ]]; then
  INSTALLED_VERSION=$(awk -F'"' '/^version=/ {print $2; exit}' "$BUILD_METADATA_FILE")
  INSTALLED_BETA=$(awk -F'"' '/^beta=/ {print $2; exit}' "$BUILD_METADATA_FILE")
  INSTALLED_COMMIT=$(awk -F'"' '/^commit=/ {print $2; exit}' "$BUILD_METADATA_FILE")
  INSTALLED_TAG=$(awk -F'"' '/^tag=/ {print $2; exit}' "$BUILD_METADATA_FILE")
fi
[[ "$INSTALLED_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || INSTALLED_VERSION="$VERSION"
[[ "$INSTALLED_BETA" =~ ^[0-9]+$ ]] || INSTALLED_BETA=""
[[ "$INSTALLED_COMMIT" =~ ^[0-9a-f]{40}$ ]] || INSTALLED_COMMIT="unknown"
[[ "$INSTALLED_TAG" =~ ^[A-Za-z0-9._/-]+$ ]] || INSTALLED_TAG=""
INSTALLED_BUILD_IDENTITY=$(UU_FORMAT_BUILD_IDENTITY "$INSTALLED_VERSION" "$INSTALLED_BRANCH" "$INSTALLED_BETA" "$INSTALLED_COMMIT")
# USED_BRANCH describes the installed source only. A bare -up is always the
# stable master target; beta/develop require an explicit selector.
BRANCH=master
SERVER_URL="https://raw.githubusercontent.com/BassT23/Proxmox/$INSTALLED_BRANCH"
DPKG_OPTIONS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
  -o DPkg::Lock::Timeout=60)
DPKG_OPTIONS_STRING="${DPKG_OPTIONS[*]}"
HEADLESS=false
IN_HEADLESS_MODE=false
if [[ "${UU_NONINTERACTIVE:-false}" == true || "${RUN_FROM_CRON:-false}" == true ]]; then
  HEADLESS=true
fi

# A configured headless mode is the persistent policy; -s/--silent remains
# the per-invocation override.  Keep this decision in one predicate so all
# update paths use the same effective semantics.
EFFECTIVE_HEADLESS() {
  [[ "${HEADLESS:-false}" == true || "${IN_HEADLESS_MODE:-false}" == true ]]
}

APT_FRONTEND_PREFIX() {
  EFFECTIVE_HEADLESS && printf 'DEBIAN_FRONTEND=noninteractive '
}

APT_COMMAND() {
  local arg is_index_refresh=false lock_timeout_configured=false
  local -a apt_options=()
  for arg in "$@"; do
    if [[ "$arg" == update ]]; then
      is_index_refresh=true
    fi
    if [[ "$arg" == DPkg::Lock::Timeout=* || "$arg" == -oDPkg::Lock::Timeout=* ]]; then
      lock_timeout_configured=true
    fi
  done
  [[ "$lock_timeout_configured" == true ]] ||
    apt_options=(-o "DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT")
  if EFFECTIVE_HEADLESS; then
    if [[ "$is_index_refresh" == true ]]; then
      timeout "$APT_INDEX_REFRESH_TIMEOUT" env DEBIAN_FRONTEND=noninteractive \
        apt-get "${apt_options[@]}" "$@"
    else
      DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" "$@"
    fi
  else
    if [[ "$is_index_refresh" == true ]]; then
      timeout "$APT_INDEX_REFRESH_TIMEOUT" apt-get "${apt_options[@]}" "$@"
    else
      apt-get "${apt_options[@]}" "$@"
    fi
  fi
}

APT_CLEANING_FAILED() {
  local target="$1" kind="$2" step="$3" rc="$4" output="${5:-}"
  local display_kind="$kind"
  [[ "$kind" == lxc ]] && display_kind=LXC
  [[ "$kind" == vm ]] && display_kind=VM
  [[ "$kind" == host ]] && display_kind='Proxmox host'
  UPDATE_TARGET_APT_CLEANING_FAILURE_STEP["$target"]="$step"
  UPDATE_TARGET_APT_CLEANING_FAILURE_RC["$target"]="$rc"
  UPDATE_TARGET_APT_CLEANING_FAILURE_MESSAGE["$target"]="APT $step failed for $display_kind $target (exit code $rc)"
  UPDATE_FAILURE=true
  [[ "${EXIT_ON_ERROR:-true}" == false ]] || UPDATE_ABORT_AFTER_CURRENT_TARGET=true
  ID="$target"
  NAME="$display_kind $target"
  ERROR_CODE="$rc"
  ERROR_MSG="${UPDATE_TARGET_APT_CLEANING_FAILURE_MESSAGE[$target]}"
  if [[ -n "$output" && "$output" != 'The command output was streamed directly above.' ]]; then
    ERROR_MSG+=$'\n'"$output"
  fi
  printf '⚠ %s; the package upgrade itself completed. Refreshing package status before finalizing the failed update result.\n' \
    "${ERROR_MSG%%$'\n'*}" >&2
  ERROR
}

RUN_APT_CLEANING_STEP() {
  local target="$1" kind="$2" step="$3" rc
  shift 3
  if RUN_APT_MUTATION "$target" "$kind" "$@"; then
    return 0
  else
    rc=$?
  fi
  APT_CLEANING_FAILED "$target" "$kind" "$step" "$rc" \
    "${UPDATE_STEP_OUTPUT:-${QEMU_EXEC_OUTPUT:-}}"
  return "$rc"
}

# Optional dpkg repair is deliberately a preflight, not a generic APT error
# retry. dpkg --audit is read-only and only a non-empty successful result is
# considered proof of an interrupted package configuration. Every transport
# performs the same audit -> one repair -> audit sequence after its existing
# safety gate and before the first package-mutating APT command for that target.
DPKG_REPAIR_TIMEOUT="${UU_DPKG_REPAIR_TIMEOUT:-120}"
if [[ ! "$DPKG_REPAIR_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
  DPKG_REPAIR_TIMEOUT=120
elif (( DPKG_REPAIR_TIMEOUT > 600 )); then
  DPKG_REPAIR_TIMEOUT=600
fi
DPKG_REPAIR_ERROR=""

# shellcheck disable=SC2329
DPKG_REPAIR_RUN_LOCAL() {
  local action="$1"
  case "$action" in
    audit)
      timeout "$DPKG_REPAIR_TIMEOUT" dpkg --audit
      ;;
    repair)
      timeout "$DPKG_REPAIR_TIMEOUT" env DEBIAN_FRONTEND=noninteractive \
        dpkg --configure -a --force-confdef --force-confold
      ;;
    *) return 2 ;;
  esac
}

# shellcheck disable=SC2329
DPKG_REPAIR_RUN_LXC() {
  local action="$1" target="$2"
  case "$action" in
    audit)
      UU_CHECK_PCT_COMMAND_TIMEOUT="$DPKG_REPAIR_TIMEOUT" \
        RUN_PCT_COMMAND "$target" bash -c 'dpkg --audit'
      ;;
    repair)
      UU_CHECK_PCT_COMMAND_TIMEOUT="$DPKG_REPAIR_TIMEOUT" \
        RUN_PCT_COMMAND "$target" bash -c \
        'DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold'
      ;;
    *) return 2 ;;
  esac
}

# shellcheck disable=SC2329
DPKG_REPAIR_RUN_SSH() {
  local action="$1" host="$2" port="$3" user="$4"
  case "$action" in
    audit)
      UU_SSH_COMMAND_TIMEOUT="$DPKG_REPAIR_TIMEOUT" \
        RUN_SSH_COMMAND "$host" "$port" "$user" 'dpkg --audit'
      ;;
    repair)
      UU_SSH_COMMAND_TIMEOUT="$DPKG_REPAIR_TIMEOUT" \
        RUN_SSH_COMMAND "$host" "$port" "$user" \
        'DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold'
      ;;
    *) return 2 ;
  esac
}

# shellcheck disable=SC2329
DPKG_REPAIR_RUN_QGA() {
  local action="$1" target="$2"
  case "$action" in
    audit)
      RUN_QEMU_COMMAND "$target" --timeout "$DPKG_REPAIR_TIMEOUT" -- \
        bash -c 'dpkg --audit'
      ;;
    repair)
      RUN_QEMU_COMMAND "$target" --timeout "$DPKG_REPAIR_TIMEOUT" -- \
        bash -c 'DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold'
      ;;
    *) return 2 ;
  esac
}

DPKG_REPAIR_PREPARE() {
  local key="$1" label="$2" runner="$3" audit_output audit_rc
  shift 3
  if [[ "$key" == lxc:* || "$key" == vm:* ]]; then
    GUEST_LIFECYCLE_MUTATION_GUARD || return 41
  fi
  DPKG_REPAIR_ERROR=""
  [[ "${APT_AUTO_REPAIR_DPKG:-false}" == true ]] || return 0
  [[ -n "${DPKG_REPAIR_CHECKED[$key]+set}" ]] && return 0
  DPKG_REPAIR_CHECKED["$key"]=true

  audit_rc=0
  audit_output=$("$runner" audit "$@" 2>&1) || audit_rc=$?
  if [[ "$audit_rc" -ne 0 ]]; then
    # An unavailable read-only probe is not proof of a broken dpkg state.
    # Leave the normal APT error handling in charge and never repair blindly.
    printf 'DPKG_REPAIR_CHECK_UNAVAILABLE: %s\n' "$label"
    return 0
  fi
  [[ -n "${audit_output//[[:space:]]/}" ]] || return 0

  printf 'DPKG_REPAIR_BEGIN: %s\n' "$label"
  if [[ "$key" == host:* ]]; then
    printf 'DPKG_REPAIR_WARNING: the Proxmox host has no configured guest snapshot/backup gate.\n'
  else
    printf 'DPKG_REPAIR_INFO: existing snapshot/backup gate completed before repair.\n'
  fi
  if ! "$runner" repair "$@"; then
    DPKG_REPAIR_ERROR="DPKG_REPAIR_FAILED"
    printf '%s: %s\n' "$DPKG_REPAIR_ERROR" "$label" >&2
    return 1
  fi

  audit_rc=0
  audit_output=$("$runner" audit "$@" 2>&1) || audit_rc=$?
  if [[ "$audit_rc" -ne 0 || -n "${audit_output//[[:space:]]/}" ]]; then
    DPKG_REPAIR_ERROR="DPKG_REPAIR_FAILED"
    printf '%s: %s (dpkg audit still reports an interrupted state)\n' \
      "$DPKG_REPAIR_ERROR" "$label" >&2
    return 1
  fi
  printf 'DPKG_REPAIR_COMPLETE: %s\n' "$label"
}

# Tag filter
# shellcheck disable=SC1091
. "$LOCAL_FILES/tag-filter.sh"
USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"

# Colors
if ! declare -f STATUS_MODEL_CONFIGURE_CLI_COLORS >/dev/null 2>&1; then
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
      BL="\e[36m"; OR="\e[1;33m"; RD="\e[1;91m"; GN="\e[1;92m"; CL="\e[0m"
    else
      BL=""; OR=""; RD=""; GN=""; CL=""
    fi
  }
fi
STATUS_MODEL_CONFIGURE_CLI_COLORS

DOWNLOAD_SHELL_FILE() {
  local url="$1" temporary headers http_code retry_after
  mkdir -p "$TEMP_FOLDER" || return 1
  temporary=$(mktemp "$TEMP_FOLDER/download.sh.XXXXXX") || return 1
  headers=$(mktemp "$TEMP_FOLDER/download.headers.XXXXXX") || { rm -f -- "$temporary"; return 1; }
  http_code=$(curl -4 -sS -fSL --retry 0 --connect-timeout 5 --max-time 120 \
    -D "$headers" -o "$temporary" -w '%{http_code}' "$url" 2>/dev/null) || {
    if [[ "$http_code" == 429 ]]; then
      retry_after=$(awk 'BEGIN{IGNORECASE=1} /^Retry-After:/ {sub(/^[^:]*:[[:space:]]*/, ""); print; exit}' "$headers")
      if [[ -n "$retry_after" ]]; then
        echo "GitHub temporarily rate-limited the download (Retry-After: $retry_after). Please retry later." >&2
      else
        echo "GitHub temporarily rate-limited the download. Please retry later." >&2
      fi
    else
      echo "Download failed (HTTP ${http_code:-unavailable})." >&2
    fi
    rm -f -- "$temporary" "$headers"
    return 1
  }
  if [[ ! -s "$temporary" ]] || ! [[ "$(head -n 1 "$temporary")" =~ ^#!.*(bash|sh) ]] || ! bash -n "$temporary"; then
    echo "Downloaded installer failed shell validation." >&2
    rm -f -- "$temporary" "$headers"
    return 1
  fi
  rm -f -- "$headers"
  printf '%s\n' "$temporary"
}

# Opt-in protection for externally managed Updater source distributions.
# This blocks source replacement only; package/guest updates, read-only checks,
# status queries, and uninstall remain available.
CHECK_EXTERNAL_RELEASE_PIN() {
  local pin="/etc/ultimate-updater/.source-release-pin"
  if [[ -e "$pin" || -L "$pin" ]]; then
    printf '%s\n' \
      'Externally managed Updater source is pinned; use the external verified release procedure instead.' >&2
    return 78
  fi
  return 0
}

UPDATER_SELF_UPDATE_DISABLED() {
  [[ "${UU_REMOTE_NODE_HANDOFF:-false}" == true ||
    "${UU_TEMPORARY_WORKER:-false}" == true ]]
}

RUN_DOWNLOADED_INSTALLER() {
  if UPDATER_SELF_UPDATE_DISABLED; then
    printf 'Updater installer is disabled in a temporary remote worker.\n' >&2
    return 2
  fi
  local installer_path rc command source_url
  local -a environment=()
  source_url=$1
  shift
  while [[ $# -gt 0 && "$1" == *=* ]]; do
    environment+=("$1")
    shift
  done
  command=${1:-}
  shift || true
  if [[ "$command" != uninstall ]]; then
    CHECK_EXTERNAL_RELEASE_PIN || return $?
  fi
  installer_path=$(DOWNLOAD_SHELL_FILE "$source_url") || return 1
  env "${environment[@]}" bash "$installer_path" "$command" "$@"
  rc=$?
  rm -f -- "$installer_path"
  return "$rc"
}



SHOULD_CLEAR_UPDATE_HEADER() {
  [[ -t 0 && -e /dev/tty && -w /dev/tty && "${TERM:-}" != "" && "${TERM:-}" != dumb ]] || return 1
  [[ "${UU_MANAGED_OUTPUT:-false}" != true ]] || return 1
  [[ "${UU_NONINTERACTIVE:-false}" != true && "${UU_JOB_SOURCE:-}" != scheduler ]]
}

CLEAR_UPDATE_HEADER() {
  SHOULD_CLEAR_UPDATE_HEADER || return 0
  clear > /dev/tty 2>/dev/null || true
}

# Header
HEADER_INFO () {
  CLEAR_UPDATE_HEADER
  echo -e "\n \
    https://github.com/BassT23/Proxmox\n"
  cat <<'EOF'
 The __  ______  _                 __
    / / / / / /_(_)___ ___  ____ _/ /____
   / / / / / __/ / __ `__ \/ __ `/ __/ _ \
  / /_/ / / /_/ / / / / / / /_/ / /_/  __/
  \____/_/\__/_/_/ /_/ /_/\____/\__/\___/
     __  __          __      __
    / / / /___  ____/ /___ _/ /____  ____
   / / / / __ \/ __  / __ `/ __/ _ \/ __/
  / /_/ / /_/ / /_/ / /_/ / /_/  __/ /
  \____/ ____/\____/\____/\__/\___/_/
      /_/                for Proxmox VE
EOF
  if [[ "$INFO" != false ]]; then
    echo -e "\n \
          ***  Mode: $MODE***"
    if EFFECTIVE_HEADLESS; then
      echo -e "           ***    Headless    ***"
    else
      echo -e "           ***   Interactive  ***"
    fi
  fi
  CHECK_ROOT
  CHECK_INTERNET
  if [[ "$INFO" != false && "$CHECK_VERSION" == true ]] &&
    ! UPDATER_SELF_UPDATE_DISABLED; then
    VERSION_CHECK
  else
    echo
  fi
  # Print tag selection summary captured during config parse
  [[ "${TAG_LOG:-}" == "true" ]] && type print_tag_log >/dev/null 2>&1 && { print_tag_log; echo; } || true
}

# Check root
CHECK_ROOT () {
  if [[ "$RICM" != true && "$EUID" -ne 0 ]]; then
      echo -e "\n${RD:-} ⚠ --- Please run this as root --- ⚠${CL:-}\n"
      exit 2
  fi
}

START_INITIAL_INVENTORY () {
  local job_runner="$LOCAL_FILES/job-runner.sh" cli="$LOCAL_FILES/ultimate-updater" output
  [[ "$EUID" -eq 0 ]] || { echo -e "${RD:-}❌ Initial inventory requires root.${CL:-}" >&2; return 2; }
  [[ -x "$job_runner" && -x "$cli" ]] || {
    echo -e "${RD:-}❌ Initial inventory infrastructure is unavailable.${CL:-}" >&2
    return 1
  }
  if ! output=$(UU_JOB_SOURCE=initial-inventory timeout 15 "$job_runner" start-check all-systems "$cli" all 2>&1); then
    printf '%s\n' "$output" >&2
    return 1
  fi
  INITIAL_INVENTORY_CLI=true
  echo 'Initial inventory started.'
  printf '%s\n' "$output"
}

# Check internet status
CHECK_INTERNET () {
  local attempt delay command_rc=0 timeout_seconds="${UU_GLOBAL_INTERNET_TIMEOUT:-10}"
  local executable="${CHECK_URL_EXE:-ping}"
  local error_code=CONNECTIVITY_FAILED error_message
  [[ "$timeout_seconds" =~ ^[0-9]+$ && "$timeout_seconds" -gt 0 ]] || timeout_seconds=10
  if [[ -z "${CHECK_URL:-}" ]]; then
    error_code=CONNECTIVITY_CONFIGURATION_INVALID
    command_rc=2
    error_message='The configured connectivity-check address is empty.'
  elif ! command -v "$executable" >/dev/null 2>&1; then
    error_code=CONNECTIVITY_PROBE_UNAVAILABLE
    command_rc=127
    error_message='The configured connectivity probe program is not available on the host.'
  elif ! command -v timeout >/dev/null 2>&1; then
    error_code=CONNECTIVITY_CHECK_UNCLASSIFIED
    command_rc=127
    error_message='The timeout utility required to bound the host connectivity probe is unavailable.'
  else
    error_message='The configured connectivity probe returned failure; this alone does not establish that DNS or general Internet access is unavailable.'
  fi
  if [[ "$error_code" == CONNECTIVITY_CONFIGURATION_INVALID ||
    "$error_code" == CONNECTIVITY_PROBE_UNAVAILABLE ||
    "$error_code" == CONNECTIVITY_CHECK_UNCLASSIFIED ]]; then
    printf 'HOST_CONNECTIVITY_CHECK_FAILED code=%s; %s\n' "$error_code" "$error_message" >&2
    echo -e "\n${OR:-} ❌ Host update blocked: $error_message${CL:-}\n" >&2
    exit 2
  fi
  for attempt in 1 2 3; do
    if timeout --kill-after=2s "$timeout_seconds" "$executable" -q -c1 "$CHECK_URL" &>/dev/null; then
      [[ "$attempt" -gt 1 ]] && echo -e "${GN:-}✅ Internet connection available${CL:-}"
      return 0
    else
      command_rc=$?
    fi
    if [[ "$attempt" -lt 3 ]]; then
      delay=$((attempt + 1))
      echo "Configured connectivity probe failed (attempt $attempt/3, exit $command_rc), retrying..." >&2
      sleep "$delay"
    fi
  done
  if [[ "$command_rc" -eq 124 ]]; then
    error_code=CONNECTIVITY_CHECK_TIMEOUT
    error_message='The configured host connectivity probe timed out; its result is unknown.'
  else
    error_code=CONNECTIVITY_FAILED
    error_message='The configured connectivity probe returned failure; this alone does not establish that DNS or general Internet access is unavailable.'
  fi
  printf 'HOST_CONNECTIVITY_CHECK_FAILED code=%s exit_code=%s\n' "$error_code" "$command_rc" >&2
  echo -e "\n${OR:-} ❌ Host update blocked [$error_code, exit $command_rc]: $error_message${CL:-}\n" >&2
  exit 2
}

# Keep the guest connectivity gate shared across LXC, SSH-VM and QGA-VM
# updates.  Only this read-only probe is retried; package mutation and guest
# lifecycle commands remain single-shot and fail closed.
UPDATE_GUEST_INTERNET_COMMAND() {
  local executable="${CHECK_URL_EXE:-ping}" url="${CHECK_URL:-}"
  UU_CONNECTIVITY_PROBE_COMMAND "$executable" "$url" false
}

UPDATE_GUEST_INTERNET_PCT() {
  local command output command_rc=0
  command=$(UPDATE_GUEST_INTERNET_COMMAND) || return 1
  output=$(RUN_PCT_COMMAND "$1" bash -c "$command" 2>&1) || command_rc=$?
  if [[ "$command_rc" -eq 0 ]]; then return 0; fi
  UU_CONNECTIVITY_CLASSIFY_FAILURE pct "$command_rc" "$output"
  return "$command_rc"
}

UPDATE_GUEST_INTERNET_SSH() {
  local command output command_rc=0
  command=$(UPDATE_GUEST_INTERNET_COMMAND) || return 1
  output=$(RUN_SSH_COMMAND "$1" "$2" "$3" "$command" 2>&1) || command_rc=$?
  if [[ "$command_rc" -eq 0 ]]; then return 0; fi
  UU_CONNECTIVITY_CLASSIFY_FAILURE ssh "$command_rc" "$output"
  return "$command_rc"
}

UPDATE_GUEST_INTERNET_QGA() {
  local command command_rc=0
  command=$(UPDATE_GUEST_INTERNET_COMMAND) || return 1
  QEMU_EXEC_ERROR_CLASS=""
  QEMU_EXEC_STDOUT=""
  QEMU_EXEC_STDERR=""
  QEMU_EXEC_OUTPUT=""
  RUN_QEMU_COMMAND "$1" -- bash -c "$command" >/dev/null || command_rc=$?
  [[ "$command_rc" -eq 0 ]] && return 0
  UU_CONNECTIVITY_CLASSIFY_FAILURE qga "$command_rc" \
    "${QEMU_EXEC_STDOUT:-}${QEMU_EXEC_STDERR:-}${QEMU_EXEC_OUTPUT:-}" "${QEMU_EXEC_ERROR_CLASS:-}"
  return "$command_rc"
}

UPDATE_GUEST_INTERNET_RETRY() {
  local command_rc=0
  UPDATE_GUEST_INTERNET_COMMAND >/dev/null || command_rc=$?
  if [[ "$command_rc" -ne 0 ]]; then
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CONFIGURATION_INVALID
    UU_CONNECTIVITY_ERROR_MESSAGE='The configured connectivity-check address is empty or invalid.'
    # shellcheck disable=SC2034 # consumed by UPDATE_GUEST_INTERNET_REPORT_FAILURE
    UU_CONNECTIVITY_ERROR_RC="$command_rc"
    return 1
  fi
  UU_RETRY_READONLY_PROBE "$@"
}

UPDATE_GUEST_INTERNET_REPORT_FAILURE() {
  local kind="${1:-guest}" target="${2:-unknown}"
  printf '❌ Update blocked by connectivity preflight for %s %s [%s, exit %s]: %s\n' \
    "$kind" "$target" "${UU_CONNECTIVITY_ERROR_CODE:-CONNECTIVITY_CHECK_UNCLASSIFIED}" \
    "${UU_CONNECTIVITY_ERROR_RC:-unknown}" \
    "${UU_CONNECTIVITY_ERROR_MESSAGE:-The probe result could not be classified.}" >&2
}

ARGUMENTS () {
  while [[ $# -gt 0 ]]; do
    local ARGUMENT="$1"
    case "$ARGUMENT" in
      [0-9][0-9][0-9]*)
        if [[ ! "$ARGUMENT" =~ ^[0-9]{3,9}$ ]]; then
          echo -e "\n${RD:-} ❌ Error: Invalid numeric target \"$ARGUMENT\"${CL:-}" >&2
          USAGE
          exit 2
        fi
        COMMAND=true
        SINGLE_UPDATE=true
        MODE=" Single "
        ONLY=$ARGUMENT
        if declare -f cluster_target_resolve >/dev/null 2>&1 &&
          { [[ -n "${UU_CLUSTER_RESOURCES_JSON:-}" ]] || command -v pvesh >/dev/null 2>&1; }; then
          if cluster_target_resolve "$ARGUMENT"; then
            if ! API_UPDATE_TARGET_IDENTITY_GUARD "$ARGUMENT" "$CLUSTER_TARGET_KIND"; then
              printf 'API_TARGET_IDENTITY_MISMATCH: target identity changed before update execution.\n' >&2
              return 46
            fi
            if [[ "$CLUSTER_TARGET_LOCAL" == false ]]; then
              DISPATCH_SINGLE_TARGET_REMOTE "$ARGUMENT" || return $?
              REMOTE_TARGET_DISPATCHED=true
              shift
              continue
            fi
          else
            local cluster_result=$?
            case "$cluster_result" in
              1) echo -e "${RD:-}❌ Target $ARGUMENT not found in Proxmox cluster${CL:-}" >&2 ;;
              2) echo -e "${RD:-}❌ Target ID must be numeric: $ARGUMENT${CL:-}" >&2 ;;
              4) echo -e "${RD:-}❌ Target ID $ARGUMENT is ambiguous across the cluster${CL:-}" >&2 ;;
              *) echo -e "${RD:-}❌ Could not read the Proxmox cluster inventory${CL:-}" >&2 ;;
            esac
            return "$cluster_result"
          fi
        fi
        HEADER_INFO
        if [[ $EXIT_ON_ERROR == false ]]; then echo -e "ℹ ${OR:-} Continue after errors: enabled${CL:-}\n"; else echo -e "ℹ ${OR:-} Continue after errors: disabled${CL:-}\n"; fi
        echo -e "ℹ ${OR:-} Updating only LXC/VM $ARGUMENT${CL:-}\n"
        CONTAINER_UPDATE_START
        VM_UPDATE_START
        ;;
      -h|--help) NON_UPDATE_COMMAND=true; USAGE; exit 0 ;;
      -v|--version) NON_UPDATE_COMMAND=true; VERSION_CHECK; exit 0 ;;
      -s|--silent) HEADLESS=true ;;
      -c) RICM=true ;;
      -w) WELCOME_SCREEN=true ;;
      host)
        COMMAND=true
        TAG_LOG=true
        if ! API_UPDATE_TARGET_IDENTITY_GUARD host host; then
          printf 'API_TARGET_IDENTITY_MISMATCH: node identity changed before update execution.\n' >&2
          return 46
        fi
        if [[ "${UU_SELECTED_GUEST_DISPATCH:-false}" == true ]]; then
          if ! UPDATE_SELECTED_GUEST_DISPATCH_VALIDATE; then
            printf 'Remote selected-guest scope is invalid; refusing guest updates.\n' >&2
            return 46
          fi
          UU_SELECTED_GUEST_DISPATCH_VALIDATED=true
          export UU_SELECTED_GUEST_DISPATCH_VALIDATED
        fi
        if [[ "$RICM" != true ]]; then
          MODE="  Host  "
          HEADER_INFO
          if [[ $EXIT_ON_ERROR == false ]]; then echo -e "ℹ ${OR:-} Continue after errors: enabled${CL:-}\n"; else echo -e "ℹ ${OR:-} Continue after errors: disabled${CL:-}\n"; fi
        fi
        echo -e "🔄${GN:-} Updating Host${CL:-} : ${GN:-}$IP | ($HOSTNAME)${CL:-}\n"
        if [[ "$WITH_HOST" == true && "${UU_INTERNAL_SKIP_HOST_TARGET:-false}" != true ]]; then
          UPDATE_HOST_ITSELF
          CHOST=""
        else
          echo -e "⏩${BL:-} Skipped host itself by the user${CL:-}\n\n"
        fi
        if [[ "${UU_UPDATE_SCOPE:-}" == host ]]; then
          echo -e "⏩${BL:-} Skipped all containers and VMs: host-only update${CL:-}\n"
        elif [[ "$WITH_LXC" == true ]]; then
          CONTAINER_UPDATE_START
        else
          echo -e "⏩${BL:-} Skipped all containers by the user${CL:-}\n"
        fi
        if [[ "${UU_UPDATE_SCOPE:-}" != host && "$WITH_VM" == true ]]; then
          VM_UPDATE_START
        elif [[ "${UU_UPDATE_SCOPE:-}" != host ]]; then
          echo -e "⏩${BL:-} Skipped all VMs by the user${CL:-}\n"
        fi
        ;;
      cluster)
        COMMAND=true
        MODE="Cluster "
        HEADER_INFO
        HOST_UPDATE_START
        ;;
      uninstall)
        COMMAND=true
        UNINSTALL
        # shellcheck disable=SC2317
        exit 2
        ;;
      master|beta|develop)
        if [[ "$2" != -up ]]; then
          echo -e "\n${OR:-}  Wrong usage! Use branch update like this:${CL:-}"
          echo -e "  update $ARGUMENT -up\n"
          exit 2
        fi
        BRANCH=$ARGUMENT
        EXPLICIT_BRANCH=true
        ;;
      -up)
        COMMAND=true
        # BRANCH is initialized to master. An explicit selector above is the
        # only way to target beta or develop.
        UPDATE
        exit $?
        ;;
      -dist-upgrade)
        INFO=false
        HEADER_INFO
        COMMAND=true
        READ_CONFIG
        CHECK_DIST=true
        CONTAINER_UPDATE_START
        exit 2
        ;;
      -check)
        local check_rc=0
        CHECK_ONLY_RUN=true
        "$LOCAL_FILES/check-updates.sh" || check_rc=$?
        exit "$check_rc"
        ;;
      inventory)
        COMMAND=true
        START_INITIAL_INVENTORY
        exit $?
        ;;
      status)
        INFO=false
        HEADER_INFO
        COMMAND=true
        STATUS
        exit 2
        ;;
      *)
        echo -e "\n${RD:-} ❌ Error: Got an unexpected argument \"$ARGUMENT\"${CL:-}";
        USAGE;
        exit 2;
        ;;
    esac
    shift
  done
}

# Usage
USAGE () {
  if ! EFFECTIVE_HEADLESS; then
    echo -e "Usage: $0 [OPTIONS...] {COMMAND}\n"
    echo -e "[OPTIONS] Manages the Ultimate Updater:"
    echo -e "======================================"
    echo -e "  master               Use master branch"
    echo -e "  beta                 Use beta branch (pre-release)"
    echo -e "  develop              Use develop branch\n"
    echo -e "{COMMAND}:"
    echo -e "========="
    echo -e "  -s --silent          Silent / Headless Mode"
    echo -e "  -h --help            Show help menu"
    echo -e "  -v --version         Show The Ultimate Updater version"
    echo -e "  -dist-upgrade        Run distribution upgrade (Debian 12 -> 13)"
    echo -e "  -check               Run check-updates.sh"
    echo -e "  inventory            Start a read-only initial inventory job"
    echo -e "  -up                  Update/install the stable master branch"
    echo -e "  master -up           Explicitly install/update master"
    echo -e "  beta -up             Explicitly install/update beta"
    echo -e "  develop -up          Explicitly install/update develop"
    echo -e "  status               Show Status (Version Infos)"
    echo -e "  uninstall            Uninstall The Ultimate Updater\n"
    echo -e "  host                 Host-Mode"
    echo -e "  cluster              Cluster-Mode\n"
    echo -e "Report issues at: <https://github.com/BassT23/Proxmox/issues>\n"
  fi
}

# Version Check / Update Message in Header
RUN_BRANCH_UPDATE () {
  if UPDATER_SELF_UPDATE_DISABLED; then
    printf 'Updater installer is disabled in a temporary remote worker.\n' >&2
    return 2
  fi
  local target_branch=$1 installer cache_buster
  CHECK_EXTERNAL_RELEASE_PIN || return $?
  cache_buster=$(date +%s)

  if ! installer=$(DOWNLOAD_SHELL_FILE "https://raw.githubusercontent.com/BassT23/Proxmox/refs/heads/$target_branch/install.sh?uu_cache=$cache_buster"); then
    echo -e "${RD:-}Unable to download the $target_branch installer.${CL:-}"
    return 1
  fi
  env UU_TARGET_BRANCH="$target_branch" bash "$installer" update
  local rc=$?
  rm -f -- "$installer"
  return "$rc"
}

SHOW_UPDATE_NOTICE () {
  local target_branch=$1 remote_version=$2 remote_commit=${3:-} remote_beta=${4:-}
  local available_identity
  available_identity=$(UU_FORMAT_BUILD_IDENTITY "$remote_version" "$target_branch" "$remote_beta" "$remote_commit")

  echo -e "${OR:-}*** A newer version is available ***${CL:-}\n\
       Installed: $INSTALLED_BUILD_IDENTITY\n       Available: $available_identity"
  if ! EFFECTIVE_HEADLESS; then
    echo -e "${OR:-}Want to update The Ultimate Updater first?${CL:-}"
    read -p "Type [Y/y] or Enter for yes - anything else will skip: " -r
    if [[ "$REPLY" =~ ^[Yy]$ || "$REPLY" = "" ]]; then
      RUN_BRANCH_UPDATE "$target_branch"
    fi
    echo
  fi
}

VERSION_CHECK () {
  if UPDATER_SELF_UPDATE_DISABLED; then
    printf 'Updater version check skipped in a temporary remote worker.\n'
    return 0
  fi
  local candidate remote_version remote_available=false current_commit remote_beta
  local -a candidates
  local branch_for_status=${INSTALLED_BRANCH:-master}

  LOCAL_VERSION="$INSTALLED_VERSION"
  case "$branch_for_status" in
    master) candidates=(master) ;;
    beta) candidates=(master beta) ;;
    develop) candidates=(master beta develop) ;;
    *)
      echo -e "${OR:-}The configured branch '$branch_for_status' is not active; use master, beta, or develop.${CL:-}"
      echo -e "                 Ultimate Updater $INSTALLED_BUILD_IDENTITY"
      return 0
      ;;
  esac

  if [[ "$branch_for_status" == develop ]]; then
    echo -e "${OR:-}*** The Ultimate Updater is on develop branch ***${CL:-}"
  elif [[ "$branch_for_status" == beta ]]; then
    echo -e "${OR:-}*** The Ultimate Updater is on beta branch (pre-release) ***${CL:-}"
  fi
  VERSION_NOT_SHOW=false
  for candidate in "${candidates[@]}"; do
    if ! remote_version=$(FETCH_REMOTE_VERSION "$candidate" update.sh); then
      echo -e "${OR:-}Unable to read the $candidate version from GitHub.${CL:-}"
      continue
    fi
    remote_available=true
    if version_is_less "$LOCAL_VERSION" "$remote_version"; then
      SHOW_UPDATE_NOTICE "$candidate" "$remote_version"
      VERSION_NOT_SHOW=true
      break
    fi
  done
  if [[ "$VERSION_NOT_SHOW" != true && "$remote_available" == true ]]; then
    current_commit=$(FETCH_REMOTE_COMMIT "$branch_for_status" || true)
    if [[ "$branch_for_status" != master && "$current_commit" =~ ^[0-9a-f]{40}$ && "$current_commit" != "$INSTALLED_COMMIT" ]]; then
      remote_beta=$(FETCH_REMOTE_BETA "$branch_for_status" || true)
      SHOW_UPDATE_NOTICE "$branch_for_status" "$INSTALLED_VERSION" "$current_commit" "$remote_beta"
      VERSION_NOT_SHOW=true
    fi
  fi
  if [[ "$VERSION_NOT_SHOW" != true && "$remote_available" == true ]]; then
    echo -e "${GN:-}       The Ultimate Updater is UpToDate${CL:-}"
    echo -e "                 Ultimate Updater $INSTALLED_BUILD_IDENTITY"
  elif [[ "$VERSION_NOT_SHOW" != true ]]; then
    echo -e "${OR:-}       Unable to verify the remote version${CL:-}"
    echo -e "                 Ultimate Updater $INSTALLED_BUILD_IDENTITY"
  fi
}

# Update The Ultimate Updater
SAME_INSTALLED_TARGET_IDENTITY() {
  [[ "$INSTALLED_BRANCH" == "$BRANCH" ]] || return 1
  [[ "$INSTALLED_VERSION" == "$target_version" ]] || return 1
  [[ "$installed_commit" =~ ^[0-9a-f]{40}$ && "$target_commit" == "$installed_commit" ]] || return 1
  if [[ "$BRANCH" == beta ]]; then
    [[ "$target_beta" =~ ^[0-9]+$ && "$INSTALLED_BETA" == "$target_beta" ]] || return 1
  fi
  return 0
}

UPDATE () {
  if UPDATER_SELF_UPDATE_DISABLED; then
    printf 'Updater self-update is disabled in a temporary remote worker.\n' >&2
    return 2
  fi
  SELF_UPDATE_RUN=true
  local installed_version target_version target_commit installed_commit target_beta cache_buster
  CHECK_EXTERNAL_RELEASE_PIN || return $?
  cache_buster=$(date +%s)
  installed_version=$(awk -F'"' '/^VERSION=/ {print $2; exit}' "$LOCAL_FILES/update.sh" 2>/dev/null || true)
  if ! target_version=$(FETCH_REMOTE_VERSION "$BRANCH" update.sh); then
    echo -e "${RD:-}Unable to determine the target version for branch $BRANCH; update aborted before mutation.${CL:-}" >&2
    return 2
  fi
  installed_commit=$(awk -F'"' '/^commit=/ {print $2; exit}' "$BUILD_METADATA_FILE" 2>/dev/null || true)
  target_commit=$(FETCH_REMOTE_COMMIT "$BRANCH" || true)
  target_beta=$(FETCH_REMOTE_BETA "$BRANCH" || true)
  if SAME_INSTALLED_TARGET_IDENTITY; then
    echo -e "${GN:-}       The Ultimate Updater is UpToDate${CL:-}"
    echo -e "                 Ultimate Updater $INSTALLED_BUILD_IDENTITY"
    return 0
  fi
  if version_is_less "$target_version" "$installed_version"; then
    echo -e "\n${OR:-}⚠ Downgrade notice${CL:-}\n"
    echo -e "You are currently running Ultimate Updater $installed_version."
    echo -e "The $BRANCH branch currently provides version $target_version."
    echo -e "Running this command will downgrade Ultimate Updater to version $target_version.\n"
    echo -e "The downgrade is not performed automatically. Continue with downgrade? [y/N]"
    if [[ "${UU_NONINTERACTIVE:-false}" == true || ! -t 0 ]]; then
      echo -e "${RD:-}Interactive confirmation required for a downgrade; update aborted before mutation.${CL:-}" >&2
      return 2
    fi
    read -r -p "Continue with downgrade? [y/N] " downgrade_reply
    if [[ ! "$downgrade_reply" =~ ^[Yy]$ ]]; then
      echo "Downgrade cancelled by user."
      return 0
    fi
  fi
  if [[ "${EXPLICIT_BRANCH:-false}" == true && "$BRANCH" != "$INSTALLED_BRANCH" ]]; then
    PRINT_BRANCH_PROMPT
    if [[ "${UU_NONINTERACTIVE:-false}" != true && -t 0 ]]; then
      read -r -p "Type [Y/y] or [Enter] for yes - anything else will exit: " branch_reply
      if [[ "$branch_reply" =~ ^[Nn] || ( -n "$branch_reply" && ! "$branch_reply" =~ ^[Yy]$ ) ]]; then
        return 2
      fi
    fi
  fi
  if [[ "${UU_NONINTERACTIVE:-false}" == true || ! -t 0 ]]; then
    RUN_DOWNLOADED_INSTALLER "https://raw.githubusercontent.com/BassT23/Proxmox/refs/heads/$BRANCH/install.sh?uu_cache=$cache_buster" \
      UU_TARGET_BRANCH="$BRANCH" UU_NONINTERACTIVE=true update
    return $?
  fi
  RUN_DOWNLOADED_INSTALLER "https://raw.githubusercontent.com/BassT23/Proxmox/refs/heads/$BRANCH/install.sh?uu_cache=$cache_buster" \
    UU_TARGET_BRANCH="$BRANCH" UU_UPGRADE_INTERACTIVE=true UU_INTERACTIVE_INSTALLER=true UU_NONINTERACTIVE=true update
  return $?
}

PRINT_BRANCH_PROMPT () {
  local branch_color=""
  case "$BRANCH" in
    beta) branch_color="$OR" ;;
    develop) branch_color="$RD" ;;
  esac
  if [[ -n "$branch_color" ]]; then
    printf 'Update to %b%s%b branch?\n' "$branch_color" "$BRANCH" "$CL"
  else
    printf 'Update to %s branch?\n' "$BRANCH"
  fi
}

# Uninstall
UNINSTALL () {
  echo -e "\n⚠ ${OR:-} Uninstall The Ultimate Updater${CL:-}\n"
  echo -e "${RD:-}Really want to remove The Ultimate Updater?${CL:-}"
  read -p "Type [Y/y] for yes - anything else will exit: " -r
  if [[ "$REPLY" =~ ^[Yy]$ ]]; then
    RUN_DOWNLOADED_INSTALLER "$SERVER_URL/install.sh" uninstall
    exit 2
  else
    exit 2
  fi
}

# Get the exact commit currently served by the installed branch.  This is
# metadata for comparison only; the installer writes the installed commit.
FETCH_REMOTE_COMMIT() {
  local branch="$1"
  [[ "$branch" =~ ^(master|beta|develop)$ ]] || return 1
  curl -4 -sS --connect-timeout 5 --max-time 15 \
    "https://api.github.com/repos/BassT23/Proxmox/commits/$branch" 2>/dev/null |
    awk -F'"' '/"sha"[[:space:]]*:/ {print $4; exit}'
}

FETCH_REMOTE_BETA() {
  local branch="$1"
  [[ "$branch" =~ ^(beta|develop)$ ]] || return 1
  curl -4 -sS --connect-timeout 5 --max-time 15 \
    "https://raw.githubusercontent.com/BassT23/Proxmox/$branch/product-metadata.sh" 2>/dev/null |
    awk -F'"' '/^BETA_VERSION=/ {print $2; exit}'
}

# Get Server Versions
STATUS () {
  local branch_for_status=${INSTALLED_BRANCH:-master} component label local_file local_version remote_version remote_commit remote_beta
  local -a components=(
    "Updater|update.sh|$LOCAL_FILES/update.sh"
    "Extras|update-extras.sh|$LOCAL_FILES/update-extras.sh"
    "Config|update.conf|$LOCAL_FILES/update.conf"
  )

  if [[ "$WELCOME_SCREEN" == true ]]; then
    components+=("Welcome|welcome-screen.sh|/etc/update-motd.d/01-welcome-screen")
    components+=("Check|check-updates.sh|$LOCAL_FILES/check-updates.sh")
  fi
  if [[ "$branch_for_status" != master && "$branch_for_status" != beta && "$branch_for_status" != develop ]]; then
    echo -e "${RD:-}Unknown branch '$branch_for_status'; status cannot be retrieved.${CL:-}"
    return 1
  fi

  printf 'Ultimate Updater %s\n\n' "$INSTALLED_BUILD_IDENTITY"
  echo -e "${OR:-}  Version overview ($branch_for_status)${CL:-}\n"
  printf 'Installed product version: %s\n' "$INSTALLED_VERSION"
  printf 'Installed beta: %s\n' "${INSTALLED_BETA:-—}"
  printf 'Installed commit: %s\n' "${INSTALLED_COMMIT:-unknown}"
  remote_commit=$(FETCH_REMOTE_COMMIT "$branch_for_status" || true)
  [[ "$remote_commit" =~ ^[0-9a-f]{40}$ ]] || remote_commit="unavailable"
  remote_beta=$(FETCH_REMOTE_BETA "$branch_for_status" || true)
  printf 'Available commit: %s\n' "$remote_commit"
  printf 'Available beta: %s\n' "${remote_beta:-—}"
  printf 'Installed tag: %s\n\n' "${INSTALLED_TAG:-—}"
  printf '%-12s %-9s %-9s\n' "Component" "Local" "Server"
  printf '%-12s %-9s %-9s\n' "---------" "-----" "------"
  for component in "${components[@]}"; do
    IFS='|' read -r label component local_file <<< "$component"
    local_version=$(awk -F'"' '/^VERSION=/ {print $2; exit}' "$local_file" 2>/dev/null || true)
    remote_version=$(FETCH_REMOTE_VERSION "$branch_for_status" "$component" 5 || true)
    if [[ -z "$local_version" ]]; then local_version="unknown"; fi
    if [[ -z "$remote_version" ]]; then remote_version="unavailable"; fi
    if [[ "$local_version" == "$remote_version" ]]; then
      printf '%-12s %b%-9s%b %-9s\n' "$label" "${GN:-}" "$local_version" "${CL:-}" "$remote_version"
    else
      printf '%-12s %-9s %b%-9s%b\n' "$label" "$local_version" "${OR:-}" "$remote_version" "${CL:-}"
    fi
  done
  echo
}

# Read Config File
READ_CONFIG () {
  LOG_FILE=$(awk -F'"' '/^LOG_FILE=/ {print $2}' "$CONFIG_FILE")
  ERROR_LOG_FILE=$(awk -F'"' '/^ERROR_LOG_FILE=/ {print $2}' "$CONFIG_FILE")
  CHECK_VERSION=$(awk -F'"' '/^VERSION_CHECK=/ {print $2}' "$CONFIG_FILE")
  CHECK_URL=$(awk -F'"' '/^URL_FOR_INTERNET_CHECK=/ {print $2}' "$CONFIG_FILE")
  CHECK_URL_EXE=$(awk -F'"' '/^EXE_FOR_INTERNET_CHECK=/ {print $2}' "$CONFIG_FILE")
  CHECK_URL_EXE="${CHECK_URL_EXE:-ping}"
  SSH_PORT=$(awk -F'"' '/^SSH_PORT=/ {print $2}' "$CONFIG_FILE")
  EXIT_ON_ERROR=$(awk -F'"' '/^EXIT_ON_ERROR=/ {print $2}' "$CONFIG_FILE")
  REBOOT_IF_NEEDED=$(awk -F'"' '/^REBOOT_IF_NEEDED=/ {print $2; exit}' "$CONFIG_FILE")
  [[ "$REBOOT_IF_NEEDED" == true ]] || REBOOT_IF_NEEDED=false
  APT_AUTO_REPAIR_DPKG=$(awk -F'"' '/^APT_AUTO_REPAIR_DPKG=/ {print $2; exit}' "$CONFIG_FILE")
  [[ "$APT_AUTO_REPAIR_DPKG" == true ]] || APT_AUTO_REPAIR_DPKG=false
  WITH_HOST=$(awk -F'"' '/^WITH_HOST=/ {print $2}' "$CONFIG_FILE")
  WITH_LXC=$(awk -F'"' '/^WITH_LXC=/ {print $2}' "$CONFIG_FILE")
  WITH_VM=$(awk -F'"' '/^WITH_VM=/ {print $2}' "$CONFIG_FILE")
  RUNNING_CONTAINER=$(awk -F'"' '/^RUNNING_CONTAINER=/ {print $2}' "$CONFIG_FILE")
  STOPPED_CONTAINER=$(awk -F'"' '/^STOPPED_CONTAINER=/ {print $2}' "$CONFIG_FILE")
  RUNNING_VM=$(awk -F'"' '/^RUNNING_VM=/ {print $2}' "$CONFIG_FILE")
  STOPPED_VM=$(awk -F'"' '/^STOPPED_VM=/ {print $2}' "$CONFIG_FILE")
  FREEBSD_UPDATES=$(awk -F'"' '/^FREEBSD_UPDATES=/ {print $2}' "$CONFIG_FILE")
  WINDOWS_UPDATE_ENABLED=$(awk -F'"' '/^WINDOWS_UPDATE_ENABLED=/ {print $2}' "$CONFIG_FILE")
  WINDOWS_UPDATE_ENABLED="${WINDOWS_UPDATE_ENABLED:-false}"
  SNAPSHOT=$(awk -F'"' '/^SNAPSHOT/ {print $2}' "$CONFIG_FILE")
  KEEP_SNAPSHOT=$(awk -F'"' '/^KEEP_SNAPSHOTS=/ {print $2}' "$CONFIG_FILE")
  KEEP_SNAPSHOT="${KEEP_SNAPSHOT:-$(awk -F'"' '/^KEEP_SNAPSHOT=/ {print $2}' "$CONFIG_FILE")}"
  KEEP_SNAPSHOT="${KEEP_SNAPSHOT:-3}"
  BACKUP=$(awk -F'"' '/^BACKUP=/ {print $2}' "$CONFIG_FILE")
  BACKUP_MODE=$(awk -F'"' '/^BACKUP_MODE=/ {print $2}' "$CONFIG_FILE")
  BACKUP_STORAGE=$(awk -F'"' '/^BACKUP_STORAGE=/ {print $2}' "$CONFIG_FILE")
  # Old BACKUP_LXC_MP values are intentionally ignored. Only BACKUP=true
  # authorizes a vzdump operation.
  BACKUP_MODE="${BACKUP_MODE:-snapshot}"
  BACKUP_STORAGE="${BACKUP_STORAGE-}"
  LXC_START_DELAY=$(awk -F'"' '/^LXC_START_DELAY=/ {print $2}' "$CONFIG_FILE")
  LXC_START_DELAY="${LXC_START_DELAY:-5}"
  EXTRA_GLOBAL=$(awk -F'"' '/^EXTRA_GLOBAL=/ {print $2}' "$CONFIG_FILE")
  PIHOLE=$(awk -F'"' '/^PIHOLE=/ {print $2}' "$CONFIG_FILE")
  IOBROKER=$(awk -F'"' '/^IOBROKER=/ {print $2}' "$CONFIG_FILE")
  PTERODACTYL=$(awk -F'"' '/^PTERODACTYL=/ {print $2}' "$CONFIG_FILE")
  OCTOPRINT=$(awk -F'"' '/^OCTOPRINT=/ {print $2}' "$CONFIG_FILE")
  DOCKER_COMPOSE=$(awk -F'"' '/^DOCKER_COMPOSE=/ {print $2}' "$CONFIG_FILE")
  COMPOSE_PATH=$(awk -F'"' '/^COMPOSE_PATH=/ {print $2}' "$CONFIG_FILE")
  INCLUDE_HELPER_SCRIPTS=$(awk -F'"' '/^INCLUDE_HELPER_SCRIPTS=/ {print $2}' "$CONFIG_FILE")
  IN_HEADLESS_MODE=$(awk -F'"' '/^IN_HEADLESS_MODE=/ {print $2}' "$CONFIG_FILE")
  [[ "$IN_HEADLESS_MODE" == true ]] || IN_HEADLESS_MODE=false
  [[ "${UU_NONINTERACTIVE:-false}" == true || "${RUN_FROM_CRON:-false}" == true ]] && IN_HEADLESS_MODE=true
  EXTRA_IN_HEADLESS="$IN_HEADLESS_MODE"
  EXCLUDED=$(awk -F'"' '/^EXCLUDE=/ {print $2}' "$CONFIG_FILE")
  ONLY=$(awk -F'"' '/^ONLY=/ {print $2}' "$CONFIG_FILE")
  USE_INTERNAL_TARGET_SELECTION=$(awk -F'"' '/^USE_INTERNAL_TARGET_SELECTION=/ {print $2}' "$CONFIG_FILE")
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  INCLUDE_PHASED_UPDATES=$(awk -F'"' '/^INCLUDE_PHASED_UPDATES=/ {print $2}' "$CONFIG_FILE")
  VM_DIST_UPGRADE=$(awk -F'"' '/^VM_DIST_UPGRADE=/ {print $2}' "$CONFIG_FILE")
  INCLUDE_FSTRIM=$(awk -F'"' '/^INCLUDE_FSTRIM=/ {print $2}' "$CONFIG_FILE")
  FSTRIM_WITH_MOUNTPOINT=$(awk -F'"' '/^FSTRIM_WITH_MOUNTPOINT=/ {print $2}' "$CONFIG_FILE")
  PACMAN_ENVIRONMENT=$(awk -F'"' '/^PACMAN_ENVIRONMENT=/ {print $2}' "$CONFIG_FILE")
  if declare -f apply_only_exclude_tags >/dev/null 2>&1; then
    export UU_FILTER_SCOPE=update
    if ! apply_only_exclude_tags ONLY EXCLUDED &&
      [[ "${TARGET_SELECTION_RUNTIME_ERROR:-false}" == true ]]; then
      printf 'Internal target selection runtime is unavailable; refusing legacy fallback.\n' >&2
      return 1
    fi
  fi
  EMAIL_USER=$(awk -F'"' '/^EMAIL_USER=/ {print $2}' "$CONFIG_FILE")
  EMAIL_USER="${EMAIL_USER:-root}"
  EMAIL_ONLY_ERROR=$(awk -F'"' '/^EMAIL_ONLY_ERROR=/ {print $2}' "$CONFIG_FILE")
  EMAIL_SENDER=$(awk -F'"' '/^EMAIL_SENDER=/ {print $2}' $CONFIG_FILE)
  EMAIL_ONLY_ERROR="${EMAIL_ONLY_ERROR:-false}"
  EMAIL_SENDER="${EMAIL_SENDER:-$USER}"
  if declare -f STATUS_MODEL_EXPAND_SENDER >/dev/null 2>&1; then
    EMAIL_SENDER=$(STATUS_MODEL_EXPAND_SENDER "$EMAIL_SENDER")
  fi
}

INITIALIZE_JOB_RUNTIME_PATHS() {
  local runtime_base
  RUNTIME_CANON_LOG_FILE="$LOG_FILE"
  RUNTIME_CANON_ERROR_LOG_FILE="$ERROR_LOG_FILE"
  if [[ -z "$JOB_RUNTIME_WORK_DIR" && -z "${UU_TEMP_STATE_DIR+x}" ]]; then
    runtime_base="$LOCAL_FILES/temp"
    mkdir -p -- "$runtime_base" || return 1
    JOB_RUNTIME_WORK_DIR=$(mktemp -d -- "$runtime_base/update.XXXXXX") || return 1
    JOB_RUNTIME_OWNED=true
  fi
  if [[ -n "$JOB_RUNTIME_WORK_DIR" ]]; then
    TEMP_STATE_DIR="${UU_TEMP_STATE_DIR:-$JOB_RUNTIME_WORK_DIR/temp}"
    CHECK_OUTPUT_FILE="${UU_CHECK_OUTPUT_FILE:-$JOB_RUNTIME_WORK_DIR/check-output}"
    MAIL_OUTPUT_FILE="${UU_MAIL_OUTPUT_FILE:-$JOB_RUNTIME_WORK_DIR/mail-output}"
    LOG_FILE="${UU_JOB_LOG_FILE:-$JOB_RUNTIME_WORK_DIR/update.log}"
    ERROR_LOG_FILE="${UU_JOB_ERROR_LOG_FILE:-$JOB_RUNTIME_WORK_DIR/error.log}"
    UU_JOB_WORK_DIR="$JOB_RUNTIME_WORK_DIR"
    export UU_JOB_WORK_DIR
  else
    TEMP_STATE_DIR="${UU_TEMP_STATE_DIR:-$TEMP_STATE_DIR}"
    CHECK_OUTPUT_FILE="${UU_CHECK_OUTPUT_FILE:-$TEMP_STATE_DIR/check-output}"
    MAIL_OUTPUT_FILE="${UU_MAIL_OUTPUT_FILE:-$TEMP_STATE_DIR/mail-output}"
  fi
  if ! mkdir -p -- "$TEMP_STATE_DIR"; then
    if [[ "$JOB_RUNTIME_OWNED" == true && -n "$JOB_RUNTIME_WORK_DIR" &&
      "$JOB_RUNTIME_WORK_DIR" == "$LOCAL_FILES"/temp/update.* && ! -L "$JOB_RUNTIME_WORK_DIR" ]]; then
      rm -rf -- "$JOB_RUNTIME_WORK_DIR" || true
    fi
    return 1
  fi
  UU_TEMP_STATE_DIR="$TEMP_STATE_DIR"
  UU_CHECK_OUTPUT_FILE="$CHECK_OUTPUT_FILE"
  UU_MAIL_OUTPUT_FILE="$MAIL_OUTPUT_FILE"
  export UU_TEMP_STATE_DIR UU_CHECK_OUTPUT_FILE UU_MAIL_OUTPUT_FILE
  export UU_JOB_RUNTIME_ACTIVE=true
}

PUBLISH_RUNTIME_FILE() {
  local source="$1" destination="$2" destination_dir destination_name temp_file metadata uid gid mode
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
    metadata=$(stat -c '%u %g %a' -- "$destination") || {
      rm -f -- "$temp_file"
      return 1
    }
    read -r uid gid mode <<< "$metadata"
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

FINALIZE_JOB_RUNTIME() {
  local rc=0
  if declare -F STOP_LOGGING >/dev/null 2>&1; then
    STOP_LOGGING
  fi
  if ((${#OPTIONAL_PROTECTION_DIAGNOSTICS[@]} > 0)); then
    if [[ -n "${LOG_FILE:-}" ]]; then
      {
        printf '\n--- Snapshot/backup diagnostics ---\n'
        printf '%s\n' "${OPTIONAL_PROTECTION_DIAGNOSTICS[@]}"
      } >> "$LOG_FILE" || rc=1
    else
      rc=1
    fi
    OPTIONAL_PROTECTION_DIAGNOSTICS=()
  fi
  if [[ "${UU_JOB_RUNTIME_MANAGED:-false}" != true ]]; then
    PUBLISH_RUNTIME_FILE "$LOG_FILE" "$RUNTIME_CANON_LOG_FILE" || rc=1
    PUBLISH_RUNTIME_FILE "$ERROR_LOG_FILE" "$RUNTIME_CANON_ERROR_LOG_FILE" || rc=1
    PUBLISH_RUNTIME_FILE "$CHECK_OUTPUT_FILE" "$LOCAL_FILES/check-output" || rc=1
  fi
  if [[ "$JOB_RUNTIME_OWNED" == true && -n "$JOB_RUNTIME_WORK_DIR" &&
    "$JOB_RUNTIME_WORK_DIR" == "$LOCAL_FILES"/temp/update.* && ! -L "$JOB_RUNTIME_WORK_DIR" ]]; then
    rm -rf -- "$JOB_RUNTIME_WORK_DIR" || rc=1
  fi
  return "$rc"
}

GET_BACKUP_STORAGE () {
  local configured_storage storage_status backup_storage

  configured_storage="$BACKUP_STORAGE"
  if [[ -n "$configured_storage" ]]; then
    storage_status=$(pvesm status -content backup 2>/dev/null |
      awk -v storage="$configured_storage" '$1 == storage {print $3; exit}')
    if [[ -z "$storage_status" ]]; then
      echo -e "❌${RD:-} Configured backup storage '$configured_storage' does not exist or does not support backups${CL:-}" >&2
      return 1
    elif [[ "$storage_status" != active ]]; then
      echo -e "❌${RD:-} Configured backup storage '$configured_storage' is not active${CL:-}" >&2
      return 1
    fi
    printf '%s\n' "$configured_storage"
    return 0
  fi

  backup_storage=$(pvesm status -content backup 2>/dev/null |
    awk 'NR > 1 && $3 == "active" {print $1; exit}')
  if [[ -z "$backup_storage" ]]; then
    echo -e "❌${RD:-} No active backup storage is available${CL:-}" >&2
    return 1
  fi
  printf '%s\n' "$backup_storage"
}

# Snapshot/Backup
CAPTURE_POST_UPDATE_STATUS() {
  local target="$1" kind="$2" refresh_rc=0 artifact_dir output_file="${3:-}" output_capture=""
  POST_UPDATE_STATUS_CAPTURE_RC=0
  [[ "${UU_POST_UPDATE_STATUS_CAPTURE:-true}" == false ]] && return 0
  artifact_dir="${UU_REMOTE_WORK_DIR:-$TEMP_STATE_DIR}"
  if ! mkdir -p -- "$artifact_dir" "$TEMP_STATE_DIR"; then
    # A failed artifact directory setup is an incomplete capture.  Preserve a
    # non-zero marker when the local temp directory is still writable; the job
    # runner must not turn this into a completed update.
    refresh_rc=87
    printf '%s\n' "$refresh_rc" > "$TEMP_STATE_DIR/post-update-status.rc" 2>/dev/null || true
    POST_UPDATE_STATUS_CAPTURE_RC="$refresh_rc"
    return 0
  fi
  if [[ -x "$CHECK_SCRIPT" && -f "$LOCAL_FILES/status-model.sh" ]]; then
    # A post-update capture observes one target while the global status model
    # remains authoritative for the whole inventory.  Keep the existing
    # records and merge this fresh target observation into them.
    if [[ -n "$output_file" ]] && output_capture=$(mktemp "$artifact_dir/.post-update-status-output.XXXXXX"); then
      STATUS_MODEL_SCRIPT="$LOCAL_FILES/status-model.sh" \
      STATUS_MODEL_FILE="$LOCAL_FILES/status.json" \
      STATUS_MODEL_RECORD_FILE="$TEMP_STATE_DIR/post-update-status.records" \
      STATUS_MODEL_DIAGNOSTICS_FILE="$artifact_dir/post-update-status.diagnostics" \
      STATUS_MODEL_PARTIAL=true UU_REMOTE_DEFER_STATUS_FINISH=false TAG_OUTPUT=false \
      UU_DEFER_NOTIFICATION=true UU_EXPLICIT_TARGET_CHECK=true \
      "$CHECK_SCRIPT" "$kind" "$target" </dev/null >"$output_capture" || refresh_rc=$?
      tee -a "$output_file" < "$output_capture" || true
      rm -f -- "$output_capture"
    else
      STATUS_MODEL_SCRIPT="$LOCAL_FILES/status-model.sh" \
      STATUS_MODEL_FILE="$LOCAL_FILES/status.json" \
      STATUS_MODEL_RECORD_FILE="$TEMP_STATE_DIR/post-update-status.records" \
      STATUS_MODEL_DIAGNOSTICS_FILE="$artifact_dir/post-update-status.diagnostics" \
      STATUS_MODEL_PARTIAL=true UU_REMOTE_DEFER_STATUS_FINISH=false TAG_OUTPUT=false \
      UU_DEFER_NOTIFICATION=true UU_EXPLICIT_TARGET_CHECK=true \
      "$CHECK_SCRIPT" "$kind" "$target" </dev/null || refresh_rc=$?
    fi
    if [[ "$refresh_rc" -eq 0 ]]; then
      if declare -F STATUS_MODEL_VALIDATE_TARGET_FILE >/dev/null 2>&1; then
        STATUS_MODEL_VALIDATE_TARGET_FILE "$LOCAL_FILES/status.json" "$target" || refresh_rc=$?
      else
        refresh_rc=87
        printf 'POST_UPDATE_CAPTURE_STATUS_VALIDATOR_UNAVAILABLE\n' >&2
      fi
    fi
  elif [[ ! -x "$CHECK_SCRIPT" ]]; then
    refresh_rc=127
    printf 'POST_UPDATE_CAPTURE_HELPER_NOT_EXECUTABLE: %s\n' "$CHECK_SCRIPT" >&2
  else
    refresh_rc=87
    printf 'POST_UPDATE_CAPTURE_STATUS_HELPER_MISSING: %s/status-model.sh\n' "$LOCAL_FILES" >&2
  fi
  printf '%s\n' "$refresh_rc" > "$artifact_dir/post-update-status.rc"
  POST_UPDATE_STATUS_CAPTURE_RC="$refresh_rc"
  return 0
}

# Guest package checks are deferred until the outer lifecycle has completed
# the matching package-mutation reservation.  The post-update capture is the
# single authoritative check and also writes the handoff artifact consumed by
# job-runner; running UPDATE_CHECK from inside UPDATE_CONTAINER/UPDATE_VM would
# start a second check while the mutation is still reserved.
QUEUE_GUEST_POST_UPDATE_CHECK() {
  [[ -n "$1" ]] || return 2
  UPDATE_POST_CHECK_PENDING_TARGET="$1"
}

FINALIZE_GUEST_POST_UPDATE_STATUS() {
  local target="$1" kind="$2" mutation_completed="${3:-true}"
  local refresh_rc=0 queued=false output_file="" expected_type="$kind" expected_node mutation_kind="$kind"
  [[ "$UPDATE_POST_CHECK_PENDING_TARGET" == "$target" ]] && queued=true
  [[ "$mutation_kind" == ccontainer ]] && mutation_kind=lxc
  [[ "$mutation_kind" == cvm ]] && mutation_kind=vm
  if [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$mutation_kind:$target]-}" ]]; then
    GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$target" "$mutation_kind" || true
    UPDATE_FAILURE=true
    return 1
  fi
  if [[ "$mutation_completed" != true ]]; then
    UPDATE_FAILURE=true
    printf 'Post-update result for %s was not finalized because its package mutation reservation could not be completed.\n' \
      "$target" >&2
    return 1
  fi
  if [[ "${UU_POST_UPDATE_STATUS_CAPTURE:-true}" == false ]]; then
    # Preserve the explicit capture opt-out.  The legacy check still runs,
    # but now only after the reservation has been completed.
    if [[ "$queued" == true ]]; then
      if [[ "$kind" == ccontainer ]]; then
        CCONTAINER=true
        CVM=""
      else
        CVM=true
        CCONTAINER=""
      fi
      UPDATE_CHECK
      refresh_rc=$?
      CCONTAINER=""
      CVM=""
    else
      return 0
    fi
  else
    if [[ "$queued" == true && "$WELCOME_SCREEN" == true ]]; then
      echo -e "${OR:-}--- Check Status for Welcome-Screen ---${CL:-}"
      output_file="$CHECK_OUTPUT_FILE"
    fi
    CAPTURE_POST_UPDATE_STATUS "$target" "$kind" "$output_file"
    refresh_rc="$POST_UPDATE_STATUS_CAPTURE_RC"
    if [[ "$queued" == true && "$WELCOME_SCREEN" == true ]]; then
      echo -e "${GN:-}---          Finished check         ---${CL:-}\n"
      [[ "$WILL_STOP" != true ]] && echo
    fi
  fi

  [[ "$queued" == true ]] || return 0
  if [[ -n "${UPDATE_TARGET_APT_CLEANING_FAILURE_STEP[$target]-}" ]]; then
    local cleaning_rc="${UPDATE_TARGET_APT_CLEANING_FAILURE_RC[$target]}"
    local cleaning_step="${UPDATE_TARGET_APT_CLEANING_FAILURE_STEP[$target]}"
    if [[ "$refresh_rc" -ne 0 ]]; then
      printf 'POST_UPDATE_STATUS_REFRESH_FAILED target=%s exit_code=%s after APT %s failure; package freshness remains invalidated.\n' \
        "$target" "$refresh_rc" "$cleaning_step" >&2
    fi
    expected_type="$kind"
    [[ "$expected_type" == ccontainer ]] && expected_type=lxc
    [[ "$expected_type" == cvm ]] && expected_type=vm
    expected_node="${UU_API_EXPECTED_TARGET_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}"
    RECORD_UPDATE_RESULT "$target" failed "$cleaning_rc" "" "" "" "" "" \
      "$expected_type" "$expected_node" || return 1
    return 0
  fi
  if [[ "$refresh_rc" == 0 ]]; then
    RECORD_UPDATE_RESULT "$target" success 0 || return 1
    return 0
  fi

  printf 'POST_UPDATE_STATUS_REFRESH_FAILED target=%s exit_code=%s; package update is retained as completed with warnings.\n' \
    "$target" "$refresh_rc" >&2
  RECORD_UPDATE_RESULT "$target" completed_with_warnings 0 || return 1
}

CONTAINER_BACKUP () {
  local snapshot_requested="$SNAPSHOT" snapshot_output snapshot_rc snapshot_detail
  local backup_requested="$BACKUP" snapshot_state=not_requested

  if [[ "$snapshot_requested" == true ]]; then
    if GUEST_PROTECTION_TARGET_GUARD lxc "$CONTAINER"; then
      :
    else
      snapshot_rc=$?
      GUEST_LIFECYCLE_ERROR="pre_snapshot_guard_failed:$snapshot_rc"
      GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR"
      return 41
    fi
    if RUN_PROXMOX_CAPTURE pct snapshot "$CONTAINER" "Update_$(date '+%Y%m%d_%H%M%S')"; then
      if ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL lxc "$CONTAINER" after_snapshot; then
        GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR"
        return 41
      fi
      snapshot_state=created
      echo -e "✅${GN:-} Snapshot created${CL:-}"
      echo -e "ℹ ${GN:-} Delete old snapshots${CL:-}"
      CLEAN_OLD_SNAPSHOTS lxc "$CONTAINER" "$KEEP_SNAPSHOT" || return $?
    else
      snapshot_rc=$?
      snapshot_output="${PROXMOX_CAPTURE_OUTPUT:-}"
      snapshot_detail=$(PROXMOX_USER_DIAGNOSTIC "$snapshot_output")
      if declare -F PROXMOX_TASK_TARGET_UNVERIFIED >/dev/null 2>&1 &&
        PROXMOX_TASK_TARGET_UNVERIFIED lxc "$CONTAINER"; then
        GUEST_LIFECYCLE_ERROR="snapshot_task_completion_unverified:${PROXMOX_TASK_UNVERIFIED_TARGETS[lxc:$CONTAINER]}"
        GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR"
        return 41
      fi
      [[ -n "$snapshot_detail" || -z "${PROXMOX_TASK_LAST_DIAGNOSTIC:-}" ]] ||
        snapshot_detail="$PROXMOX_TASK_LAST_DIAGNOSTIC"
      if SNAPSHOT_OUTPUT_IS_UNSUPPORTED "$snapshot_output"; then
        snapshot_state=unsupported
        LOG_OPTIONAL_PROTECTION_DIAGNOSTIC \
          "SNAPSHOT_UNSUPPORTED target=lxc:$CONTAINER exit_code=$snapshot_rc output=${snapshot_detail:-no diagnostic output}"
        echo -e "ℹ ${OR:-} Snapshots are not supported for LXC $CONTAINER${CL:-}"
      else
        snapshot_state=failed
        LOG_OPTIONAL_PROTECTION_DIAGNOSTIC \
          "SNAPSHOT_CREATE_FAILED target=lxc:$CONTAINER exit_code=$snapshot_rc output=${snapshot_detail:-no diagnostic output}"
        printf '❌ Snapshot creation failed for LXC %s (exit code %s)%s.\n' \
          "$CONTAINER" "$snapshot_rc" "${snapshot_detail:+: $snapshot_detail}" >&2
        MARK_OPTIONAL_PROTECTION_WARNING "$CONTAINER" || return 1
      fi

      if [[ "$backup_requested" != true ]] && ! SNAPSHOT_OUTPUT_IS_UNSUPPORTED "$snapshot_output"; then
        OPTIONAL_PROTECTION_FAILURE "$CONTAINER" lxc snapshot_failed_without_backup || return 1
        return 0
      fi
    fi
  fi

  if [[ "$snapshot_state" == unsupported ]]; then
    if [[ "$backup_requested" == true ]]; then
      echo -e "💾${OR:-} Falling back to backup${CL:-}"
    else
      echo -e "⏩${OR:-} Backups are disabled; continuing without snapshot${CL:-}"
    fi
  elif [[ "$snapshot_state" == failed && "$backup_requested" == true ]]; then
    echo -e "💾${OR:-} Falling back to backup${CL:-}"
  fi

  if [[ "$backup_requested" == true ]]; then
    LXC_BACKUP_EXCLUDED_MOUNTPOINT_NOTICE "$CONTAINER"
    RUN_CONFIGURED_GUEST_BACKUP lxc "$CONTAINER"
  elif [[ "$snapshot_requested" != true ]]; then
    echo -e "⏩${OR:-} Snapshot and backup are disabled; skipping protection.${CL:-}"
  fi
}
VM_BACKUP () {
  local snapshot_requested="$SNAPSHOT" snapshot_output snapshot_rc snapshot_detail
  local backup_requested="$BACKUP" snapshot_state=not_requested

  if [[ "$snapshot_requested" == true ]]; then
    if GUEST_PROTECTION_TARGET_GUARD vm "$VM"; then
      :
    else
      snapshot_rc=$?
      GUEST_LIFECYCLE_ERROR="pre_snapshot_guard_failed:$snapshot_rc"
      GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
      return 41
    fi
    if RUN_PROXMOX_CAPTURE qm snapshot "$VM" "Update_$(date '+%Y%m%d_%H%M%S')"; then
      if ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm "$VM" after_snapshot; then
        GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
        return 41
      fi
      snapshot_state=created
      echo -e "✅${GN:-} Snapshot created${CL:-}"
      echo -e "ℹ ${GN:-} Delete old snapshot(s)${CL:-}"
      CLEAN_OLD_SNAPSHOTS vm "$VM" "$KEEP_SNAPSHOT" || return $?
    else
      snapshot_rc=$?
      snapshot_output="${PROXMOX_CAPTURE_OUTPUT:-}"
      snapshot_detail=$(PROXMOX_USER_DIAGNOSTIC "$snapshot_output")
      if declare -F PROXMOX_TASK_TARGET_UNVERIFIED >/dev/null 2>&1 &&
        PROXMOX_TASK_TARGET_UNVERIFIED vm "$VM"; then
        GUEST_LIFECYCLE_ERROR="snapshot_task_completion_unverified:${PROXMOX_TASK_UNVERIFIED_TARGETS[vm:$VM]}"
        GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
        return 41
      fi
      [[ -n "$snapshot_detail" || -z "${PROXMOX_TASK_LAST_DIAGNOSTIC:-}" ]] ||
        snapshot_detail="$PROXMOX_TASK_LAST_DIAGNOSTIC"
      if SNAPSHOT_OUTPUT_IS_UNSUPPORTED "$snapshot_output"; then
        snapshot_state=unsupported
        LOG_OPTIONAL_PROTECTION_DIAGNOSTIC \
          "SNAPSHOT_UNSUPPORTED target=vm:$VM exit_code=$snapshot_rc output=${snapshot_detail:-no diagnostic output}"
        echo -e "ℹ ${OR:-} Snapshots are not supported for VM $VM${CL:-}"
      else
        snapshot_state=failed
        LOG_OPTIONAL_PROTECTION_DIAGNOSTIC \
          "SNAPSHOT_CREATE_FAILED target=vm:$VM exit_code=$snapshot_rc output=${snapshot_detail:-no diagnostic output}"
        printf '❌ Snapshot creation failed for VM %s (exit code %s)%s.\n' \
          "$VM" "$snapshot_rc" "${snapshot_detail:+: $snapshot_detail}" >&2
        MARK_OPTIONAL_PROTECTION_WARNING "$VM" || return 1
      fi
      if [[ "$backup_requested" != true ]] && ! SNAPSHOT_OUTPUT_IS_UNSUPPORTED "$snapshot_output"; then
        OPTIONAL_PROTECTION_FAILURE "$VM" vm snapshot_failed_without_backup || return 1
        return 0
      fi
    fi
  fi

  if [[ "$snapshot_state" == unsupported ]]; then
    if [[ "$backup_requested" == true ]]; then
      echo -e "💾${OR:-} Falling back to backup${CL:-}"
    else
      echo -e "⏩${OR:-} Backups are disabled; continuing without snapshot${CL:-}"
    fi
  elif [[ "$snapshot_state" == failed && "$backup_requested" == true ]]; then
    echo -e "💾${OR:-} Falling back to backup${CL:-}"
  fi

  if [[ "$backup_requested" == true ]]; then
    RUN_CONFIGURED_GUEST_BACKUP vm "$VM"
  elif [[ "$snapshot_requested" != true ]]; then
    echo -e "⏩${OR:-} Snapshot and backup are disabled; skipping protection.${CL:-}"
  fi
}

# User scripts
USER_SCRIPTS () {
  if [[ -d $USER_SCRIPTS/$CONTAINER ]]; then
    echo -e "\n*** Run user scripts now ***\n"
    USER_SCRIPTS_LS=$(ls $USER_SCRIPTS/"$CONTAINER")
    pct exec "$CONTAINER" -- bash -c "mkdir -p $LOCAL_FILES/user-scripts"
    for SCRIPT in $USER_SCRIPTS_LS; do
      if RUN_PROXMOX_COMMAND pct push "$CONTAINER" -- "$USER_SCRIPTS"/"$CONTAINER"/"$SCRIPT" "$LOCAL_FILES"/user-scripts/"$SCRIPT"; then
        :
      else
        local transfer_rc=$?
        printf 'Could not transfer user script %s to LXC %s (exit code %s).\n' \
          "$SCRIPT" "$CONTAINER" "$transfer_rc" >&2
        return "$transfer_rc"
      fi
      pct exec "$CONTAINER" -- bash -c "chmod +x $LOCAL_FILES/user-scripts/$SCRIPT && \
                                        $LOCAL_FILES/user-scripts/$SCRIPT"
    done
    pct exec "$CONTAINER" -- bash -c "rm -rf $LOCAL_FILES || true"
    echo -e "\n*** User scripts finished ***\n"
  fi
}
USER_SCRIPTS_VM () {
  if [[ -d $USER_SCRIPTS/$VM ]]; then
    echo -e "\n*** Run user scripts now ***\n"
    USER_SCRIPTS_LS=$(ls "$USER_SCRIPTS"/"$VM")
    ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" mkdir -p $LOCAL_FILES/user-scripts/
    for SCRIPT in $USER_SCRIPTS_LS; do
      scp "$USER_SCRIPTS"/"$VM"/"$SCRIPT" "$IP":$LOCAL_FILES/user-scripts/"$SCRIPT"
      ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "chmod +x $LOCAL_FILES/user-scripts/$SCRIPT && \
                $LOCAL_FILES/user-scripts/$SCRIPT"
    done
    ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "rm -rf $LOCAL_FILES || true"
    echo -e "\n*** User scripts finished ***\n"
  fi
}

# Script-only mode is enabled by placing a .script-only marker next to the
# guest's user scripts. The hidden marker is ignored by the normal script path.
SCRIPT_ONLY_ENABLED () {
  [[ -f "$USER_SCRIPTS/$1/.script-only" ]]
}

# API-2 updates deliberately do not execute optional or user-controlled
# scripts. These target-scoped probes are read-only and run before backup,
# snapshot, guest start, or package-manager mutation. Runtime guards remain in
# EXTRAS and update-extras.sh for older or indirect callers.
API_UPDATE_GUEST_OPTIONAL_PROBE() {
  local target="$1" kind="$2" shell_name="${3:-sh}" script output rc
  local -a assignments
  script='unsafe=false
if [ "${PIHOLE:-false}" = true ] && [ -x /usr/local/bin/pihole ]; then unsafe=true; fi
if [ "${IOBROKER:-false}" = true ] && [ -d /opt/iobroker ]; then unsafe=true; fi
if [ "${PTERODACTYL:-false}" = true ] && [ -d /var/www/pterodactyl ]; then unsafe=true; fi
if [ "${OCTOPRINT:-false}" = true ] && [ -d /root/OctoPrint ]; then unsafe=true; fi
if [ "${DOCKER_COMPOSE:-false}" = true ] && { command -v docker >/dev/null 2>&1 || [ -x /usr/local/bin/docker-compose ]; } &&
   find "${COMPOSE_PATH:-/}" -type f \( -name "docker-compose.y*ml" -o -name "compose.y*ml" \) -print -quit 2>/dev/null | grep -q .; then unsafe=true; fi
if [ "${INCLUDE_HELPER_SCRIPTS:-false}" = true ] && command -v "${COMMUNITY_UPDATE_COMMAND:-update}" >/dev/null 2>&1 &&
   grep -q community-scripts "$(command -v "${COMMUNITY_UPDATE_COMMAND:-update}")" 2>/dev/null; then unsafe=true; fi
if [ "$unsafe" = true ]; then printf unsafe; else printf safe; fi'
  assignments=(
    "PIHOLE=${PIHOLE:-false}" "IOBROKER=${IOBROKER:-false}"
    "PTERODACTYL=${PTERODACTYL:-false}" "OCTOPRINT=${OCTOPRINT:-false}"
    "DOCKER_COMPOSE=${DOCKER_COMPOSE:-false}" "COMPOSE_PATH=${COMPOSE_PATH:-/}"
    "INCLUDE_HELPER_SCRIPTS=${INCLUDE_HELPER_SCRIPTS:-false}"
    "COMMUNITY_UPDATE_COMMAND=${UU_COMMUNITY_UPDATE_COMMAND:-update}"
  )
  printf -v output 'env'
  local assignment
  for assignment in "${assignments[@]}"; do
    printf -v output '%s %q' "$output" "$assignment"
  done
  printf -v output '%s %q -c %q' "$output" "$shell_name" "$script"
  case "$kind" in
    lxc|container)
      output=$(RUN_PCT_COMMAND "$target" "$shell_name" -c "${output#* }") 2>/dev/null
      rc=$?
      ;;
    host|node)
      local host_node="${UU_API_EXPECTED_TARGET_NODE:-${HOST_NODE:-}}"
      if [[ -z "$host_node" ]]; then
        local local_node
        local_node=$(cluster_target_local_node) || return 2
        if [[ "${target,,}" == "${local_node,,}" ]]; then
          host_node="$local_node"
        elif declare -f cluster_target_node_for_host >/dev/null 2>&1; then
          host_node=$(cluster_target_node_for_host "$target") || return 2
        else
          return 2
        fi
      fi
      declare -f cluster_target_node_is_local >/dev/null 2>&1 || return 2
      cluster_target_node_is_local "$host_node"
      local host_local_rc=$?
      case "$host_local_rc" in
        0)
          output=$(env "${assignments[@]}" "$shell_name" -c "$script") 2>/dev/null
          rc=$?
          ;;
        1)
          output=$(RUN_SSH_COMMAND "$target" "${INTERNAL_SSH_PORT:-${SSH_PORT:-22}}" "${INTERNAL_SSH_USER:-root}" "$shell_name" -c "${output#* }") 2>/dev/null
          rc=$?
          ;;
        *) return 2 ;;
      esac
      ;;
    vm)
      output=$(RUN_QEMU_COMMAND "$target" -- "$shell_name" -c "${output#* }") 2>/dev/null
      rc=$?
      if [[ $rc -ne 0 ]]; then
        local ip="" user="root" port="22" ssh_configured=false internal_state=3
        if [[ -f "$LOCAL_FILES/VMs/$target" ]]; then
          ssh_configured=true
          ip=$(awk -F'"' '/^IP=/ {print $2}' "$LOCAL_FILES/VMs/$target")
          user=$(awk -F'"' '/^USER=/ {print $2}' "$LOCAL_FILES/VMs/$target")
          port=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2}' "$LOCAL_FILES/VMs/$target")
          user="${user:-root}"; port="${port:-22}"
        fi
        if declare -f INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
          if INTERNAL_SSH_TARGET_STATE vm "$target"; then internal_state=0; else internal_state=$?; fi
          [[ $internal_state -eq 0 ]] && ssh_configured=true
        fi
        if [[ "$ssh_configured" == true ]] && INTERNAL_SSH_RESOLVE_VM "$target" "$ip" "$user" "$port" &&
           [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]]; then
          ip="${INTERNAL_SSH_HOST:-$ip}"; user="${INTERNAL_SSH_USER:-$user}"; port="${INTERNAL_SSH_PORT:-$port}"
          INTERNAL_SSH_USE_IDENTITY
          output=$(RUN_SSH_COMMAND "$ip" "$port" "$user" "$shell_name" -c "${output#* }") 2>/dev/null
          rc=$?
        fi
      fi
      ;;
    *) return 2 ;;
  esac
  [[ $rc -eq 0 && "$output" == unsafe ]] && return 0
  [[ $rc -eq 0 && "$output" == safe ]] && return 1
  return 2
}

API_UPDATE_OPTIONAL_FEATURES_ENABLED() {
  [[ "${EXTRA_GLOBAL:-false}" == true && "${EXTRA_IN_HEADLESS:-false}" == true ]] || return 1
  [[ "${PIHOLE:-false}" == true ||
    "${IOBROKER:-false}" == true ||
    "${PTERODACTYL:-false}" == true ||
    "${OCTOPRINT:-false}" == true ||
    "${DOCKER_COMPOSE:-false}" == true ||
    "${INCLUDE_HELPER_SCRIPTS:-false}" == true ]]
}

API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH() {
  local target="$1" kind="${2:-}" os_hint="${3:-}" pre_start="${4:-false}" script_dir="$USER_SCRIPTS/$1"
  local reason="" failure_code=42 failure_name=API_UNSAFE_SCRIPT_PATH probe_rc shell_name
  [[ "${UU_API_ACTION:-}" == update ]] || return 0
  UU_API_SCRIPT_PREFLIGHT_SAFE=false

  if SCRIPT_ONLY_ENABLED "$target"; then
    reason="script-only updates are not enabled for API actions"
  elif [[ -d "$script_dir" ]] && find "$script_dir" -maxdepth 1 -type f ! -name '.script-only' -print -quit 2>/dev/null | grep -q .; then
    if [[ "${EXTRA_GLOBAL:-false}" == true && "${EXTRA_IN_HEADLESS:-false}" == true ]]; then
      reason="custom update scripts are not enabled for API actions"
    fi
  fi

  if [[ -z "$reason" && "$pre_start" == true && "$kind" =~ ^(lxc|vm|container)$ && -z "$os_hint" ]]; then
    failure_code=43
    failure_name=API_PREFLIGHT_UNAVAILABLE
    reason="the guest operating system could not be determined without starting the guest"
  fi

  if [[ -z "$reason" && "$kind" =~ ^(host|node|lxc|vm|container)$ && "${EXTRA_GLOBAL:-false}" == true &&
    "${EXTRA_IN_HEADLESS:-false}" == true ]]; then
    case "${os_hint,,}" in
      ""|*debian*|*proxmox*|*ubuntu*|*devuan*|*fedora*|*centos*|*redhat*|*rhel*|*arch*|*alpine*)
        if [[ "$pre_start" == true ]]; then
          # A stopped guest cannot be probed through QGA, pct exec, or SSH.
          # Only continue before its start when the configured optional paths
          # are known to be disabled.  Otherwise fail closed.
          if API_UPDATE_OPTIONAL_FEATURES_ENABLED; then
            failure_code=43
            failure_name=API_PREFLIGHT_UNAVAILABLE
            reason="optional update path cannot be inspected while the guest is stopped"
          else
            UU_API_SCRIPT_PREFLIGHT_SAFE=true
          fi
        else
          shell_name="sh"
          if API_UPDATE_GUEST_OPTIONAL_PROBE "$target" "$kind" "$shell_name"; then
            probe_rc=0
          else
            probe_rc=$?
          fi
          case "$probe_rc" in
            0) reason="configured extra/community/helper updates would execute" ;;
            1) UU_API_SCRIPT_PREFLIGHT_SAFE=true ;;
            *)
              failure_code=43
              failure_name=API_PREFLIGHT_UNAVAILABLE
              reason="optional update path could not be inspected safely"
              ;;
          esac
        fi
        ;;
      *windows*|win*) ;;
      *)
        if [[ "$pre_start" == true || "$kind" == host || "$kind" == node ]]; then
          failure_code=43
          failure_name=API_PREFLIGHT_UNAVAILABLE
          reason="optional update path could not be classified safely"
        else
          shell_name="sh"
          [[ "${os_hint,,}" == *alpine* ]] && shell_name=ash
          failure_code=43
          failure_name=API_PREFLIGHT_UNAVAILABLE
          reason="optional update path could not be classified safely"
        fi
        ;;
    esac
  fi

  if [[ -n "$reason" ]]; then
    ERROR_CODE=$failure_code
    ID="$target"
    NAME="${NAME:-$target}"
    ERROR_MSG="$failure_name: $reason"
    echo -e "${RD:-}  ❌ $ERROR_MSG${CL:-}" >&2
    ERROR
    return "$failure_code"
  fi
  return 0
}
SCRIPT_ONLY_FILES () {
  SCRIPT_FILES=()
  while IFS= read -r -d '' SCRIPT_FILE; do
    SCRIPT_FILES+=("$SCRIPT_FILE")
  done < <(find "$1" -maxdepth 1 -type f ! -name '.script-only' -print0 2>/dev/null | sort -z)
}
SCRIPT_ONLY_LXC () {
  SCRIPT_ONLY_FILES "$USER_SCRIPTS/$CONTAINER"
  if [[ ${#SCRIPT_FILES[@]} -eq 0 ]]; then
    echo -e "⚠ ${OR:-}Script-only mode enabled for LXC $CONTAINER, but no user scripts were found.${CL:-}"
    SCRIPT_ONLY_ERROR="No user scripts found for LXC $CONTAINER"
    return 2
  fi
  echo -e "\n${OR:-}Script-only mode enabled for LXC $CONTAINER${CL:-}"
  echo -e "${OR:-}Skipping built-in OS update; running user scripts${CL:-}\n"
  SCRIPT_SHELL=bash
  [[ "$OS" == alpine ]] && SCRIPT_SHELL=ash
  if ! pct exec "$CONTAINER" -- "$SCRIPT_SHELL" -c "mkdir -p $LOCAL_FILES/user-scripts"; then
    SCRIPT_ONLY_ERROR="Could not prepare user-script directory in LXC $CONTAINER"
    return 1
  fi
  SCRIPT_ONLY_STATUS=0
  for SCRIPT_FILE in "${SCRIPT_FILES[@]}"; do
    SCRIPT=$(basename "$SCRIPT_FILE")
    if RUN_PROXMOX_COMMAND pct push "$CONTAINER" -- "$SCRIPT_FILE" "$LOCAL_FILES/user-scripts/$SCRIPT"; then
      :
    else
      SCRIPT_ONLY_STATUS=$?
      SCRIPT_ONLY_ERROR="Could not transfer user script $SCRIPT to LXC $CONTAINER (exit code $SCRIPT_ONLY_STATUS)"
      break
    fi
    if [[ "$OS" == alpine ]]; then
      pct exec "$CONTAINER" -- ash -c "chmod +x $LOCAL_FILES/user-scripts/$SCRIPT && $LOCAL_FILES/user-scripts/$SCRIPT"
    else
      pct exec "$CONTAINER" -- bash -c "chmod +x $LOCAL_FILES/user-scripts/$SCRIPT && $LOCAL_FILES/user-scripts/$SCRIPT"
    fi
    SCRIPT_ONLY_STATUS=$?
    if [[ $SCRIPT_ONLY_STATUS -ne 0 ]]; then
      SCRIPT_ONLY_ERROR="User script $SCRIPT in LXC $CONTAINER failed (exit code $SCRIPT_ONLY_STATUS)"
      break
    fi
  done
  pct exec "$CONTAINER" -- "$SCRIPT_SHELL" -c "rm -rf $LOCAL_FILES/user-scripts"
  if [[ $SCRIPT_ONLY_STATUS -ne 0 ]]; then
    return "$SCRIPT_ONLY_STATUS"
  fi
  echo -e "\n${GN:-}Script-only user scripts finished${CL:-}\n"
}
SCRIPT_ONLY_SSH_VM () {
  SCRIPT_ONLY_FILES "$USER_SCRIPTS/$VM"
  if [[ ${#SCRIPT_FILES[@]} -eq 0 ]]; then
    echo -e "⚠ ${OR:-}Script-only mode enabled for VM $VM, but no user scripts were found.${CL:-}"
    SCRIPT_ONLY_ERROR="No user scripts found for VM $VM"
    return 2
  fi
  echo -e "\n${OR:-}Script-only mode enabled for VM $VM via SSH${CL:-}"
  echo -e "${OR:-}Skipping built-in OS update; running user scripts${CL:-}\n"
  if ! ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" mkdir -p "$LOCAL_FILES/user-scripts"; then
    SCRIPT_ONLY_ERROR="Could not prepare user-script directory in VM $VM via SSH"
    return 1
  fi
  SCRIPT_ONLY_STATUS=0
  for SCRIPT_FILE in "${SCRIPT_FILES[@]}"; do
    SCRIPT=$(basename "$SCRIPT_FILE")
    if scp "$SCRIPT_FILE" "$IP":$LOCAL_FILES/user-scripts/"$SCRIPT"; then
      :
    else
      SCRIPT_ONLY_STATUS=$?
      SCRIPT_ONLY_ERROR="Could not transfer user script $SCRIPT to VM $VM (exit code $SCRIPT_ONLY_STATUS)"
      break
    fi
    ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "chmod +x $LOCAL_FILES/user-scripts/$SCRIPT && $LOCAL_FILES/user-scripts/$SCRIPT"
    SCRIPT_ONLY_STATUS=$?
    if [[ $SCRIPT_ONLY_STATUS -ne 0 ]]; then
      SCRIPT_ONLY_ERROR="User script $SCRIPT in VM $VM failed (exit code $SCRIPT_ONLY_STATUS)"
      break
    fi
  done
  ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "rm -rf $LOCAL_FILES/user-scripts"
  [[ $SCRIPT_ONLY_STATUS -ne 0 ]] && return "$SCRIPT_ONLY_STATUS"
  echo -e "\n${GN:-}Script-only user scripts finished${CL:-}\n"
}
SCRIPT_ONLY_QEMU_VM () {
  SCRIPT_ONLY_FILES "$USER_SCRIPTS/$VM"
  if [[ ${#SCRIPT_FILES[@]} -eq 0 ]]; then
    echo -e "⚠ ${OR:-}Script-only mode enabled for VM $VM, but no user scripts were found.${CL:-}"
    SCRIPT_ONLY_ERROR="No user scripts found for VM $VM"
    return 2
  fi
  echo -e "\n${OR:-}Script-only mode enabled for VM $VM via QEMU Guest Agent${CL:-}"
  echo -e "${OR:-}Skipping built-in OS update; running user scripts${CL:-}\n"
  if ! RUN_QEMU_COMMAND "$VM" -- bash -c "mkdir -p $LOCAL_FILES/user-scripts" >/dev/null; then
    SCRIPT_ONLY_ERROR="Could not prepare user-script directory in VM $VM via QEMU Guest Agent"
    return 1
  fi
  SCRIPT_ONLY_STATUS=0
  for SCRIPT_FILE in "${SCRIPT_FILES[@]}"; do
    SCRIPT=$(basename "$SCRIPT_FILE")
    if SCRIPT_DATA=$(base64 -w0 "$SCRIPT_FILE"); then
      :
    else
      SCRIPT_ONLY_STATUS=$?
      SCRIPT_ONLY_ERROR="Could not encode user script $SCRIPT for VM $VM (exit code $SCRIPT_ONLY_STATUS)"
      break
    fi
    if RUN_QEMU_COMMAND "$VM" -- bash -c "printf '%s' '$SCRIPT_DATA' | base64 -d > '$LOCAL_FILES/user-scripts/$SCRIPT'" >/dev/null; then
      :
    else
      SCRIPT_ONLY_STATUS=$?
      SCRIPT_ONLY_ERROR="Could not transfer user script $SCRIPT to VM $VM via QEMU Guest Agent (exit code $SCRIPT_ONLY_STATUS)"
      break
    fi
    RUN_QEMU_COMMAND "$VM" -- bash -c "chmod +x '$LOCAL_FILES/user-scripts/$SCRIPT' && '$LOCAL_FILES/user-scripts/$SCRIPT'"
    SCRIPT_ONLY_STATUS=$?
    if [[ $SCRIPT_ONLY_STATUS -ne 0 ]]; then
      SCRIPT_ONLY_ERROR="User script $SCRIPT in VM $VM failed via QEMU Guest Agent (exit code $SCRIPT_ONLY_STATUS)"
      break
    fi
  done
  RUN_QEMU_COMMAND "$VM" -- bash -c "rm -rf $LOCAL_FILES/user-scripts" >/dev/null
  [[ $SCRIPT_ONLY_STATUS -ne 0 ]] && return "$SCRIPT_ONLY_STATUS"
  echo -e "\n${GN:-}Script-only user scripts finished${CL:-}\n"
}
SCRIPT_ONLY_VM () {
  SCRIPT_ONLY_FILES "$USER_SCRIPTS/$VM"
  if [[ ${#SCRIPT_FILES[@]} -eq 0 ]]; then
    echo -e "⚠ ${OR:-}Script-only mode enabled for VM $VM, but no user scripts were found.${CL:-}"
    SCRIPT_ONLY_ERROR="No user scripts found for VM $VM"
    return 2
  fi
  if [[ -f "$LOCAL_FILES/VMs/$VM" ]]; then
    IP=$(awk -F'"' '/^IP=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    USER=$(awk -F'"' '/^USER=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    USER="${USER:-root}"
    SSH_VM_PORT=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    SSH_VM_PORT="${SSH_VM_PORT:-22}"
    if ssh -o BatchMode=yes -o ConnectTimeout=5 -q -p "$SSH_VM_PORT" "$USER@$IP" exit >/dev/null 2>&1; then
      SCRIPT_ONLY_SSH_VM
      return
    fi
  fi
  QGA_ERROR=""
  if WAIT_FOR_QGA && CHECK_QGA_EXEC; then
    SCRIPT_ONLY_QEMU_VM
    return
  fi
  SCRIPT_ONLY_ERROR="${QGA_ERROR:-Neither SSH nor QEMU Guest Agent is available for VM $VM}"
  echo -e "⚠ ${OR:-}Script-only mode enabled for VM $VM, but the QEMU path is unavailable: ${SCRIPT_ONLY_ERROR}${CL:-}"
  return 1
}

# Extras
EXTRAS () {
  local extra_rc
  if [[ "${UU_API_ACTION:-}" == update && "${UU_API_SCRIPT_PREFLIGHT_SAFE:-false}" == true ]]; then
    echo -e "\n${OR:-}--- Skip optional API update paths ---${CL:-}\n"
    return 0
  fi
  if [[ "${UU_API_ACTION:-}" == update && "${EXTRA_GLOBAL:-false}" == true &&
    "${EXTRA_IN_HEADLESS:-false}" == true ]]; then
    ERROR_CODE=42
    ID="${CONTAINER:-${VM:-${ID:-unknown}}}"
    ERROR_MSG="API_UNSAFE_SCRIPT_PATH: extra/community/helper updates are not enabled for API actions"
    ERROR
    return 42
  fi
  if [[ "$EXTRA_GLOBAL" != true ]]; then
    echo -e "\n${OR:-}--- Skip Extra Updates because of the user settings ---${CL:-}\n"
  elif EFFECTIVE_HEADLESS && [[ "$EXTRA_IN_HEADLESS" == false ]]; then
    echo -e "\n${OR:-}--- Skip Extra Updates because of Headless Mode or user settings ---${CL:-}\n"
  else
    echo -e "\n${OR:-}--- Searching for extra updates ---${CL:-}"
    if [[ "$SSH_CONNECTION" != true ]]; then
      pct exec "$CONTAINER" -- bash -c "mkdir -p $LOCAL_FILES/"
      if RUN_PROXMOX_COMMAND pct push "$CONTAINER" -- "$LOCAL_FILES/update-extras.sh" "$LOCAL_FILES/update-extras.sh"; then
        :
      else
        extra_rc=$?
        printf 'Could not transfer the extra-update helper to LXC %s (exit code %s).\n' "$CONTAINER" "$extra_rc" >&2
        return "$extra_rc"
      fi
      if RUN_PROXMOX_COMMAND pct push "$CONTAINER" -- "$LOCAL_FILES/update.conf" "$LOCAL_FILES/update.conf"; then
        :
      else
        extra_rc=$?
        printf 'Could not transfer the extra-update configuration to LXC %s (exit code %s).\n' "$CONTAINER" "$extra_rc" >&2
        return "$extra_rc"
      fi
      pct exec "$CONTAINER" -- bash -c "LOCAL_FILES='$LOCAL_FILES' chmod +x '$LOCAL_FILES/update-extras.sh' && \
                                        LOCAL_FILES='$LOCAL_FILES' '$LOCAL_FILES/update-extras.sh'; \
                                        extra_rc=\$?; rm -rf '$LOCAL_FILES'; exit \$extra_rc"
      extra_rc=$?
      [[ "$extra_rc" -eq 0 ]] || return "$extra_rc"
      USER_SCRIPTS
    # Extras in VMS with SSH_CONNECTION
    elif [[ "$USER" != root ]]; then
      echo -e "${RD:-}--- You need root user for extra updates - maybe in later relaeses possible ---${CL:-}"
    else
      ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" mkdir -p $LOCAL_FILES/
      scp $LOCAL_FILES/update-extras.sh "$IP":$LOCAL_FILES/update-extras.sh
      scp $LOCAL_FILES/update.conf "$IP":$LOCAL_FILES/update.conf
      ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "LOCAL_FILES='$LOCAL_FILES' chmod +x '$LOCAL_FILES/update-extras.sh' && \
                LOCAL_FILES='$LOCAL_FILES' '$LOCAL_FILES/update-extras.sh'; \
                extra_rc=\$?; rm -rf '$LOCAL_FILES'; exit \$extra_rc"
      extra_rc=$?
      [[ "$extra_rc" -eq 0 ]] || return "$extra_rc"
      USER_SCRIPTS_VM
    fi
    echo -e "${GN:-}---   Finished extra updates    ---${CL:-}"
    if [[ $WILL_STOP != true && $WELCOME_SCREEN != true ]]; then
      echo
    elif [[ "$WELCOME_SCREEN" == true ]]; then
      echo
    fi
  fi
}

# Extra service updates run after the guest package manager has succeeded.
# Their failures are warnings for the guest's package result, not evidence
# that APT/DNF/etc. failed. Continue-after-errors controls whether later
# targets are attempted and the overall run remains failed when disabled.
RUN_GUEST_EXTRA_UPDATES() {
  local target="$1" extra_rc
  GUEST_LIFECYCLE_MUTATION_GUARD "${GUEST_LIFECYCLE_VM_TRANSPORT:-auto}" || return 41
  if EXTRAS; then
    return 0
  else
    extra_rc=$?
  fi
  printf '⚠ Extra updates failed for %s (exit code %s); package update processing is retained.\n' \
    "$target" "$extra_rc" >&2
  UPDATE_TARGET_OPTIONAL_WARNINGS["$target"]=true
  UPDATE_WARNING=true
  UPDATE_WARNING_REAL=true
  if [[ "${EXIT_ON_ERROR:-true}" != false ]]; then
    UPDATE_FAILURE=true
    UPDATE_ABORT_AFTER_CURRENT_TARGET=true
  fi
  return 0
}

# Trim Filesystem
TRIM_FILESYSTEM() {
  if [[ "$INCLUDE_FSTRIM" == true ]]; then
    GUEST_LIFECYCLE_MUTATION_GUARD || return 41
    local ROOT_FS
    ROOT_FS=$(df -Th "/" | awk 'NR==2 {print $2}')
    local LVS
    mapfile -t LVS < <(lvs | awk -F '[[:space:]]+' 'NR>1 && (/Data%|'"vm-$CONTAINER"'/) {gsub(/%/, "", $7); print $7}')
    if [[ ${#LVS[@]} -gt 0 ]] && [[ "$ROOT_FS" == "ext4" ]]; then
      echo -e "${OR:-}--- Trimming filesystem ---${CL:-}"
      echo -e "${RD:-}Data before trim: ${LVS[*]}%${CL:-}"
      if RUN_PROXMOX_COMMAND pct fstrim "$CONTAINER" --ignore-mountpoints "$FSTRIM_WITH_MOUNTPOINT"; then
        :
      else
        local trim_rc=$?
        LOG_OPTIONAL_PROTECTION_DIAGNOSTIC \
          "FSTRIM_TASK_FAILED target=lxc:$CONTAINER exit_code=$trim_rc state=${PROXMOX_TASK_LAST_STATE:-unknown}"
        if declare -F PROXMOX_TASK_TARGET_UNVERIFIED >/dev/null 2>&1 &&
          PROXMOX_TASK_TARGET_UNVERIFIED lxc "$CONTAINER"; then
          GUEST_LIFECYCLE_ERROR="fstrim_task_completion_unverified:${PROXMOX_TASK_UNVERIFIED_TARGETS[lxc:$CONTAINER]}"
          GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR"
          return 41
        fi
        MARK_OPTIONAL_PROTECTION_WARNING "$CONTAINER" || return 1
        if [[ "${EXIT_ON_ERROR:-true}" != false ]]; then
          UPDATE_FAILURE=true
          UPDATE_ABORT_AFTER_CURRENT_TARGET=true
        fi
        return 0
      fi
      local LVS_AFTER
      mapfile -t LVS_AFTER < <(lvs | awk -F '[[:space:]]+' 'NR>1 && (/Data%|'"vm-$CONTAINER"'/) {gsub(/%/, "", $7); print $7}')
      echo -e "${GN:-}Data after trim: ${LVS_AFTER[*]}%${CL:-}\n"
      sleep 1.5
    fi
  fi
}

# Dist Upgrade
DIST_UPGRADE () {
  # debian 12 -> 13
  DEB_VERSION=$(pct exec "$CONTAINER" -- bash -c "grep -oP '(?<=^VERSION_ID=).+' /etc/os-release | tr -d '\"'")
  if [[ "$DEB_VERSION" == "12" ]]; then
    echo -e "${OR:-}✅ Debian 12 detected, want to upgrade to Debian 13?${CL:-}"
    read -p "Type [Y/y] for yes - anything else will skip: " -r
    if [[ $REPLY =~ ^[Yy]$ ]]; then
      echo
      if ! CONTAINER_BACKUP; then
        SAFETY_FAILURE=true
        ERROR_CODE=1
        ID=$CONTAINER
        ERROR_MSG="Configured snapshot/backup protection failed; distribution upgrade aborted"
        ERROR
        return 1
      fi
      if ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL lxc "$CONTAINER" after_protection; then
        GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR"
        return 1
      fi
      if ! DPKG_REPAIR_PREPARE "lxc:$CONTAINER" "LXC $CONTAINER" DPKG_REPAIR_RUN_LXC "$CONTAINER"; then
        SAFETY_FAILURE=true
        ERROR_CODE=1
        ID=$CONTAINER
        ERROR_MSG="${DPKG_REPAIR_ERROR:-DPKG_REPAIR_FAILED}"
        ERROR
        return 1
      fi
      GUEST_LIFECYCLE_MUTATION_GUARD || return 1
      echo -e "${GR:-}⏩ Upgrade to Debian 13 (Trixie) now:${CL:-}"
      echo -e "${OR:-}--- Enable stop on error ---\n${CL:-}"
      set -e
      echo -e "${OR:-}--- APT UPDATE ---${CL:-}"
      pct exec "$CONTAINER" -- bash -c "timeout $APT_INDEX_REFRESH_TIMEOUT apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT update -y"
      echo -e "${OR:-}--- APT UPGRADE ---${CL:-}"
      pct exec "$CONTAINER" -- bash -c "apt-get $DPKG_OPTIONS_STRING dist-upgrade -y"
      echo -e "${OR:-}--- Cleaning ---${CL:-}"
      pct exec "$CONTAINER" -- bash -c "apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT --purge autoremove -y && apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT autoclean -y"
      echo -e "\n${OR:-}--- Need 5Gig on root folder for upgrade - check it now ---${CL:-}"
      if [[ $(pct exec "$CONTAINER" -- bash -c "df --output=avail -BG / | tail -1 | sed 's/G//'") -gt 5 ]]; then
        echo -e "✅ OK\n"
        echo -e "${OR:-}⚠  This is the last step! !!! After all, check your repos !!!${CL:-}"
        echo -e "'sudo apt modernize-sources' could help you here."
        echo -e "Read and understand?"
        read -p "Type [Y/y] for yes - anything else will skip: " -r
        if [[ $REPLY =~ ^[Yy]$ || $REPLY = "" ]]; then
          echo -e "${OR:-}--- Change Repo to Trixie ---\n${CL:-}"
          pct exec "$CONTAINER" -- bash -c "sed -i 's/bookworm/trixie/g' /etc/apt/sources.list"
          pct exec "$CONTAINER" -- bash -c "find /etc/apt/sources.list.d -type f -exec sed -i 's/bookworm/trixie/g' {} \;"
          echo -e "${OR:-}--- APT UPDATE for Trixie ---${CL:-}"
          pct exec "$CONTAINER" -- bash -c "timeout $APT_INDEX_REFRESH_TIMEOUT apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT update -y"
          echo -e "${OR:-}--- APT UPGRADE for Trixie ---${CL:-}"
          pct exec "$CONTAINER" -- bash -c "apt-get $DPKG_OPTIONS_STRING dist-upgrade -y"
          echo -e "\n${GR:-}✅ UPGRADE to Trixie done ${CL:-}"
          echo -e "\n${OR:-}--- Restart the container now for you ---${CL:-}"
          pct exec "$CONTAINER" -- bash -c "reboot"
          echo
          return 0
        else
          echo -e "❌${BL:-} skipped\n${CL:-}"
          return 0
        fi
      else
        echo -e "❌${RD:-} need more space, pls clean up or resize disk, by yourself\n${CL:-}"
        exit 100
      fi
    else
      echo -e "❌${BL:-} skipped\n${CL:-}"
      return 0
    fi
  else
    echo -e "❌${BL:-} no Debian 12 detected\n${CL:-}"
    return 0
  fi
}

# Check Updates for Welcome-Screen
UPDATE_CHECK () {
  local status_target="" check_rc=0
  if [[ "$CHOST" == true ]]; then
    status_target="$(HOST_UPDATE_TARGET_ID)"
  elif [[ "$CCONTAINER" == true ]]; then
    status_target="$CONTAINER"
  elif [[ "$CVM" == true ]]; then
    status_target="$VM"
  fi
  [[ -n "$status_target" ]] || return 0
  if declare -f CAPTURE_UPDATE_PENDING_BEFORE >/dev/null 2>&1; then
    CAPTURE_UPDATE_PENDING_BEFORE "$status_target"
  fi
  if [[ "$WELCOME_SCREEN" == true ]]; then
    echo -e "${OR:-}--- Check Status for Welcome-Screen ---${CL:-}"
    if [[ "$CHOST" == true ]]; then
#      ssh -q -p "$SSH_PORT" "$HOSTNAME" "\"$LOCAL_FILES/check-updates.sh\" -u chost" | tee -a "$LOCAL_FILES/check-output"
      STATUS_MODEL_PARTIAL=true "$LOCAL_FILES/check-updates.sh" -u chost | tee -a "$CHECK_OUTPUT_FILE"
      check_rc=${PIPESTATUS[0]}
    elif [[ "$CCONTAINER" == true ]]; then
#      ssh -q -p "$SSH_PORT" "$HOSTNAME" "\"$LOCAL_FILES/check-updates.sh\" -u ccontainer" | tee -a $LOCAL_FILES/check-output
      STATUS_MODEL_PARTIAL=true "$LOCAL_FILES/check-updates.sh" -u ccontainer "$CONTAINER" | tee -a "$CHECK_OUTPUT_FILE"
      check_rc=${PIPESTATUS[0]}
    elif [[ "$CVM" == true ]]; then
      ssh -q -p "$SSH_PORT" "$HOSTNAME" "STATUS_MODEL_PARTIAL=true \"$LOCAL_FILES/check-updates.sh\" -u cvm \"$VM\"" | tee -a "$CHECK_OUTPUT_FILE"
      check_rc=${PIPESTATUS[0]}
    fi
  fi
  if [[ "$check_rc" -eq 0 ]]; then
    if declare -f RECORD_UPDATE_RESULT >/dev/null 2>&1; then
      RECORD_UPDATE_RESULT "$status_target" success 0 || return 1
    elif declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
      STATUS_MODEL_UPDATE_RESULT "$status_target" success 0 || return 1
    else
      return 1
    fi
  else
    if declare -f RECORD_UPDATE_RESULT >/dev/null 2>&1; then
      RECORD_UPDATE_RESULT "$status_target" failed "$check_rc" || true
    elif declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
      STATUS_MODEL_UPDATE_RESULT "$status_target" failed "$check_rc" || true
    fi
    UPDATE_FAILURE=true
    return "$check_rc"
  fi
  if [[ "$WELCOME_SCREEN" == true ]]; then
    echo -e "${GN:-}---          Finished check         ---${CL:-}\n"
    [[ "$WILL_STOP" != true ]] && echo
  else
    echo
  fi
}

UPDATE_REBOOT_STATUS_FRESH() {
  local target="$1" status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  python3 - "$status_file" "$target" "$UPDATE_RUN_STARTED_AT" <<'PY'
import json
import sys
from datetime import datetime, timezone

path, target, started = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
    record = next(item for item in payload.get("targets", [])
                  if isinstance(item, dict) and str(item.get("id")) == target)
    last_update = record.get("last_update")
    if not isinstance(last_update, dict) or last_update.get("status") != "success":
        raise ValueError
    if last_update.get("reboot_required") is not True:
        raise SystemExit(1)
    stamp = datetime.fromisoformat(str(last_update.get("timestamp", "")).replace("Z", "+00:00"))
    run_start = datetime.fromisoformat(started.replace("Z", "+00:00"))
    if stamp.tzinfo is None or run_start.tzinfo is None or stamp < run_start:
        raise SystemExit(1)
except (OSError, ValueError, StopIteration, TypeError, KeyError, json.JSONDecodeError):
    raise SystemExit(2)
raise SystemExit(0)
PY
}

AUTO_REBOOT_GUEST() {
  local kind="$1" target="$2" was_stopped="${3:-false}" reboot_rc message
  [[ "${REBOOT_IF_NEEDED:-false}" == true ]] || return 0
  if ! UPDATE_REBOOT_STATUS_FRESH "$target"; then
    return 0
  fi
  if [[ "${UU_API_ACTION:-}" == update || "${UU_API_REBOOT_ALLOWED:-true}" != true ]]; then
    echo -e "${OR:-}Reboot required for $target; automatic reboot is disabled for API updates.${CL:-}"
    return 0
  fi
  if [[ "$was_stopped" == true ]]; then
    echo -e "${OR:-}Reboot required for $target; preserving its originally stopped state.${CL:-}"
    return 0
  fi
  case "$kind" in
    lxc) echo -e "${OR:-}--- AUTOMATIC LXC REBOOT ---${CL:-}"; RUN_PROXMOX_COMMAND pct reboot "$target"; reboot_rc=$? ;;
    vm) echo -e "${OR:-}--- AUTOMATIC VM REBOOT ---${CL:-}"; RUN_PROXMOX_COMMAND qm reboot "$target"; reboot_rc=$? ;;
    *)
      echo -e "${OR:-}Automatic reboot is not supported safely for target $target; manual reboot may be required.${CL:-}" >&2
      return 0
      ;;
  esac
  if [[ "$reboot_rc" -ne 0 ]]; then
    message="Automatic reboot failed for $target (exit code $reboot_rc)"
    ERROR_CODE="$reboot_rc"
    ID="$target"
    NAME="${NAME:-$target}"
    ERROR_MSG="$message"
    ERROR
    declare -f STATUS_MODEL_REBOOT_FAILURE >/dev/null 2>&1 &&
      STATUS_MODEL_REBOOT_FAILURE "$target" "$reboot_rc" "$message" || true
    return "$reboot_rc"
  fi
  if WAIT_FOR_GUEST_REBOOT "$kind" "$target"; then
    :
  else
    reboot_rc=$?
    message="Automatic reboot task completed, but guest readiness after reboot could not be verified for $target${GUEST_LIFECYCLE_ERROR:+ ($GUEST_LIFECYCLE_ERROR)}"
    ERROR_CODE="${reboot_rc:-1}"
    ID="$target"
    NAME="${NAME:-$target}"
    ERROR_MSG="$message"
    ERROR
    declare -f STATUS_MODEL_REBOOT_FAILURE >/dev/null 2>&1 &&
      STATUS_MODEL_REBOOT_FAILURE "$target" "${ERROR_CODE:-1}" "$message" || true
    return "${ERROR_CODE:-1}"
  fi
  echo -e "${GN:-}Automatic reboot completed; guest is operational again.${CL:-}"
  return 0
}

WAIT_FOR_GUEST_REBOOT() {
  local kind="$1" target="$2" probe rc marker initial_marker="${GUEST_LIFECYCLE_BOOT_MARKER:-}"
  local wait_limit="${UU_GUEST_REBOOT_WAIT_TIMEOUT:-600}" poll_interval="${UU_GUEST_REBOOT_POLL_INTERVAL:-2}"
  local started now elapsed
  [[ -n "$initial_marker" && "${GUEST_LIFECYCLE_KIND:-}" == "$kind" &&
    "${GUEST_LIFECYCLE_TARGET:-}" == "$target" ]] || {
      GUEST_LIFECYCLE_ERROR=reboot_lifecycle_context_missing
      return 1
    }
  [[ "$wait_limit" =~ ^[0-9]+$ ]] || wait_limit=600
  [[ "$poll_interval" =~ ^[0-9]+([.][0-9]+)?$ ]] || poll_interval=2
  started=$(date +%s) || started=$SECONDS
  while :; do
    if probe=$(GUEST_LIFECYCLE_PROBE "$kind" "$target"); then
      marker="${probe##*|}"
      if [[ -n "$marker" && "$marker" != "$initial_marker" ]]; then
        GUEST_LIFECYCLE_BOOT_MARKER="$marker"
        return 0
      fi
    else
      rc=$?
      [[ "$rc" == 41 || "$rc" == 44 ]] || {
        GUEST_LIFECYCLE_ERROR="reboot_probe_failed:$rc"
        return "$rc"
      }
    fi
    now=$(date +%s) || now=$SECONDS
    elapsed=$((now - started))
    if (( elapsed >= wait_limit )); then
      GUEST_LIFECYCLE_ERROR="reboot_not_observed_with_new_boot_identity;elapsed=$elapsed"
      return 1
    fi
    sleep "$poll_interval"
  done
}

# Wait for bootup / reboot
# Container
WAIT_FOR_BOOTUP_LXC () {
  MAX_RETRIES=10
  COUNT=1
  BOOT_SHELL=bash
  [[ "$(pct config "$CONTAINER" | awk '/^ostype/ {print $2}')" == alpine ]] && BOOT_SHELL=ash
  sleep "$LXC_START_DELAY"
  while [ $COUNT -le $MAX_RETRIES ]; do
    if pct exec "$CONTAINER" -- "$BOOT_SHELL" -c "exit" >/dev/null 2>&1; then
      echo -e "✅${GN:-} $CONTAINER reachable (tryout $COUNT)\n${CL:-}"
      break
    else
      echo -e "ℹ  Tryout $COUNT/$MAX_RETRIES failed"
      sleep "$LXC_START_DELAY"
    fi
    COUNT=$((COUNT+1))
  done
  if [ $COUNT -gt $MAX_RETRIES ]; then
    echo -e "❌${RD:-} Connection to $CONTAINER after $MAX_RETRIES failed.${CL:-}\n"
    return 1
  fi
}
# VM-SSH
WAIT_FOR_BOOTUP_SSH () {
  MAX_RETRIES=10
  COUNT=1
  sleep "$SSH_START_DELAY_TIME"
  while [ $COUNT -le $MAX_RETRIES ]; do
    if ssh -o BatchMode=yes -o ConnectTimeout=5 -q -p "$SSH_VM_PORT" "$USER@$IP" exit >/dev/null 2>&1; then
      echo -e "✅${GN:-} $VM reachable (tryout $COUNT)\n${CL:-}"
      break
    else
      echo -e "ℹ  Tryout $COUNT/$MAX_RETRIES failed"
      sleep "$SSH_START_DELAY_TIME"
    fi
    COUNT=$((COUNT+1))
  done
  if [ $COUNT -gt $MAX_RETRIES ]; then
    echo -e "❌${RD:-} Connection to $VM after $MAX_RETRIES failed.${CL:-}\n"
    return 1
  fi
}

# QEMU Guest Agent readiness
WAIT_FOR_QGA () {
  local QGA_MAX_WAIT=180
  local QGA_INTERVAL=2
  local QGA_DEADLINE=$((SECONDS + QGA_MAX_WAIT))

  if [[ "$START_WAITING" == true ]]; then
    echo -e "⏳${OR:-} Wait for QEMU Guest Agent on VM $VM (up to ${QGA_MAX_WAIT}s)${CL:-}\n"
  fi
  while (( SECONDS < QGA_DEADLINE )); do
    if qm agent "$VM" ping >/dev/null 2>&1; then
      return 0
    fi
    sleep "$QGA_INTERVAL"
  done
  QGA_ERROR="Timed out waiting for QEMU Guest Agent on VM $VM."
  return 1
}

QGA_EXEC_SCRIPT="${UU_QGA_EXEC_SCRIPT:-$LOCAL_FILES/qga-guest-exec.sh}"
[[ -f "$QGA_EXEC_SCRIPT" ]] || QGA_EXEC_SCRIPT="$(dirname -- "${BASH_SOURCE[0]}")/qga-guest-exec.sh"
if [[ -f "$QGA_EXEC_SCRIPT" ]]; then
  # shellcheck source=/dev/null
  source "$QGA_EXEC_SCRIPT"
else
  QEMU_GUEST_EXEC() {
    QEMU_EXEC_STDOUT=""
    QEMU_EXEC_STDERR=""
    QEMU_EXEC_OUTPUT="QGA guest-exec helper is missing"
    QEMU_EXEC_EXITCODE=""
    QEMU_EXEC_TRANSPORT_RC=1
  }
  QEMU_GUEST_EXEC_READONLY() { QEMU_GUEST_EXEC "$@"; }
fi

# Run a QEMU command once, display its output, and return the guest exit code.
# A non-zero transport status is returned unchanged.
RUN_QEMU_COMMAND () {
  if declare -F GUEST_LIFECYCLE_MUTATION_GUARD >/dev/null 2>&1 &&
    ! GUEST_LIFECYCLE_MUTATION_GUARD qga; then
    return 41
  fi
  QEMU_GUEST_EXEC "$@"
  if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
    [[ -n "$QEMU_EXEC_OUTPUT" ]] && printf '%s\n' "$QEMU_EXEC_OUTPUT"
    return "$QEMU_EXEC_TRANSPORT_RC"
  fi
  printf '%s' "$QEMU_EXEC_STDOUT"
  if [[ -n "$QEMU_EXEC_STDERR" ]]; then
    [[ -n "$QEMU_EXEC_STDOUT" && "${QEMU_EXEC_STDOUT: -1}" != $'\n' ]] && printf '\n'
    printf '%s' "$QEMU_EXEC_STDERR"
  fi
  return "$QEMU_EXEC_EXITCODE"
}

RUN_QEMU_DURABLE () {
  local active_key="" previous_active_key=""
  if declare -F GUEST_LIFECYCLE_MUTATION_GUARD >/dev/null 2>&1 &&
    ! GUEST_LIFECYCLE_MUTATION_GUARD qga; then
    return 41
  fi
  if [[ "${VM:-}" =~ ^[0-9]+$ ]]; then
    active_key="vm:$VM"
    previous_active_key="$UPDATE_ACTIVE_APT_MUTATION_KEY"
    UPDATE_ACTIVE_APT_MUTATION_KEY="$active_key"
  fi
  QEMU_GUEST_EXEC_DURABLE "$@"
  if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
    [[ -n "$QEMU_EXEC_OUTPUT" ]] && printf '%s\n' "$QEMU_EXEC_OUTPUT"
    case "${QEMU_EXEC_ERROR_CLASS:-}" in
      QGA_START_TIMEOUT|QGA_TIMEOUT|QGA_GUEST_EXEC_STATUS|QGA_INVALID_PID)
        if [[ -n "$active_key" ]]; then
          UPDATE_TARGET_APT_MUTATION_UNVERIFIED["$active_key"]="qga-command-state-unknown:$QEMU_EXEC_TRANSPORT_RC"
          UPDATE_FAILURE=true
          SAFETY_FAILURE=true
          [[ "${EXIT_ON_ERROR:-true}" == false ]] || UPDATE_ABORT_AFTER_CURRENT_TARGET=true
          printf 'APT_MUTATION_COMPLETION_UNVERIFIED target=%s transport=%s exit_code=%s; durable guest command state is unknown, retaining package reservation.\n' \
            "$active_key" "$QEMU_EXEC_ERROR_CLASS" "$QEMU_EXEC_TRANSPORT_RC" >&2
        fi
        ;;
    esac
    if [[ -n "$active_key" && -z "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$active_key]-}" ]]; then
      UPDATE_ACTIVE_APT_MUTATION_KEY="$previous_active_key"
    fi
    return "$QEMU_EXEC_TRANSPORT_RC"
  fi
  printf '%s' "$QEMU_EXEC_STDOUT"
  if [[ -n "$active_key" && -z "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$active_key]-}" ]]; then
    UPDATE_ACTIVE_APT_MUTATION_KEY="$previous_active_key"
  fi
  return "$QEMU_EXEC_EXITCODE"
}

CHECK_QGA_EXEC () {
  QEMU_GUEST_EXEC_READONLY "$VM" -- true
  if [[ $QEMU_EXEC_TRANSPORT_RC -eq 0 && "$QEMU_EXEC_EXITCODE" -eq 0 ]]; then
    return 0
  fi
  if [[ $QEMU_EXEC_TRANSPORT_RC -eq 0 ]]; then
    QGA_ERROR="QEMU Guest Agent command failed on VM $VM (guest exit code $QEMU_EXEC_EXITCODE): $QEMU_EXEC_OUTPUT"
  else
    QGA_ERROR="QEMU Guest Agent guest-exec failed on VM $VM (transport exit code $QEMU_EXEC_TRANSPORT_RC): $QEMU_EXEC_OUTPUT"
  fi
  return 1
}

############################
########## HOST ############
############################

# Validate the controller's exact guest allow-list before a streamed host
# child (local or remote) enters its normal LXC/VM loops. This scope can only
# narrow the worker's existing configured target selection.
UPDATE_SELECTED_GUEST_DISPATCH_VALIDATE() {
  [[ "${UU_SELECTED_GUEST_DISPATCH:-false}" != true ]] && return 0
  local raw_ids="${UU_SELECTED_GUEST_TARGETS:-}" raw_pairs="${UU_SELECTED_GUEST_KINDS:-}"
  local id pair expected_id expected_kind previous index
  local -a ids=() pairs=()
  [[ "${UU_INTERNAL_SKIP_HOST_TARGET:-false}" == true &&
    "$raw_ids" =~ ^[0-9]+(,[0-9]+)*$ &&
    "$raw_pairs" =~ ^[0-9]+:(lxc|vm)(,[0-9]+:(lxc|vm))*$ ]] || return 1
  IFS=',' read -r -a ids <<< "$raw_ids"
  IFS=',' read -r -a pairs <<< "$raw_pairs"
  [[ "${#ids[@]}" -gt 0 && "${#ids[@]}" -eq "${#pairs[@]}" ]] || return 1
  for ((index=0; index<${#ids[@]}; index++)); do
    id="${ids[$index]}"
    pair="${pairs[$index]}"
    [[ "$pair" =~ ^([0-9]+):(lxc|vm)$ ]] || return 1
    expected_id="${BASH_REMATCH[1]}"
    expected_kind="${BASH_REMATCH[2]}"
    [[ "$id" == "$expected_id" ]] || return 1
    for previous in "${ids[@]:0:index}"; do
      [[ "$previous" != "$id" ]] || return 1
    done
    for previous in "${pairs[@]:0:index}"; do
      [[ "$previous" != "$id:$expected_kind" ]] || return 1
    done
  done
  return 0
}

UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS() {
  local target_id="$1" target_kind="$2" pair
  [[ "${UU_SELECTED_GUEST_DISPATCH:-false}" == true ]] || return 0
  [[ "$target_id" =~ ^[0-9]+$ && ( "$target_kind" == lxc || "$target_kind" == vm ) ]] || return 1
  [[ "${UU_SELECTED_GUEST_DISPATCH_VALIDATED:-false}" == true ]] || return 1
  local -a pairs=()
  IFS=',' read -r -a pairs <<< "${UU_SELECTED_GUEST_KINDS:-}"
  for pair in "${pairs[@]}"; do
    [[ "$pair" == "$target_id:$target_kind" ]] && return 0
  done
  return 1
}

# Host Update Start
HOST_UPDATE_START () {
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  local host_selected=true host_node host_action_selected=false
  local selected_guest_ids="" selected_guest_pairs="" selected_guest="" guest_resources_json="" guest_inventory_rc=0 required_nodes=0
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
    if ! TARGET_SELECTION_ENABLED; then
      printf 'Internal target selection is unavailable; refusing cluster update dispatch.\n' >&2
      UPDATE_FAILURE=true
      TARGET_SELECTION_RUNTIME_ERROR=true
      return 1
    fi
    UU_FILTER_SCOPE=update UU_FILTER_ELIGIBLE_IDS="$(for host in $HOSTS; do
      if declare -f cluster_target_node_for_host >/dev/null 2>&1; then
        host_node=$(cluster_target_node_for_host "$host") || continue
      else
        host_node=$(awk -v address="$host" '
          /^[[:space:]]*node[[:space:]]*\{/ { in_node=1; name=""; ring0=""; next }
          in_node && /^[[:space:]]*name[[:space:]]*:/ { name=$2; next }
          in_node && /^[[:space:]]*ring0_addr[[:space:]]*:/ { ring0=$2; next }
          in_node && /^[[:space:]]*\}/ {
            if (ring0 == address && name != "") {
              matches++
              if (matches == 1) result=name
            }
            in_node=0
          }
          END { if (matches == 1) print result; else exit 1 }
        ' /etc/corosync/corosync.conf 2>/dev/null) || continue
      fi
      printf 'host:%s ' "$host_node"
    done)" export UU_FILTER_SCOPE UU_FILTER_ELIGIBLE_IDS
    if [[ "$WITH_LXC" == true || "$WITH_VM" == true ]] &&
      declare -f cluster_target_resources_json >/dev/null 2>&1; then
      guest_resources_json=$(cluster_target_resources_json) || guest_inventory_rc=$?
    elif [[ "$WITH_LXC" == true || "$WITH_VM" == true ]]; then
      guest_inventory_rc=127
    fi
  fi
  if [[ "$RICM" != true ]]; then true > "$CHECK_OUTPUT_FILE"; fi
  for HOST in $HOSTS; do
    unset UU_INTERNAL_SKIP_HOST_TARGET UU_SELECTED_GUEST_TARGETS UU_SELECTED_GUEST_KINDS
    if declare -f cluster_target_node_for_host >/dev/null 2>&1; then
      HOST_NODE=$(cluster_target_node_for_host "$HOST")
    else
      HOST_NODE=$(awk -v address="$HOST" '
        /^[[:space:]]*node[[:space:]]*\{/ { in_node=1; name=""; ring0=""; next }
        in_node && /^[[:space:]]*name[[:space:]]*:/ { name=$2; next }
        in_node && /^[[:space:]]*ring0_addr[[:space:]]*:/ { ring0=$2; next }
        in_node && /^[[:space:]]*\}/ {
          if (ring0 == address && name != "") {
            matches++
            if (matches == 1) result=name
          }
          in_node=0
        }
        END { if (matches == 1) print result; else exit 1 }
      ' /etc/corosync/corosync.conf 2>/dev/null)
    fi
    [[ -n "$HOST_NODE" && "$HOST_NODE" != "$HOST" ]] || {
      echo -e "${RD:-}❌ Could not determine the canonical node identity for $HOST; skipping host update${CL:-}" >&2
      UPDATE_FAILURE=true
      continue
    }
    host_selected=true
    host_action_selected=false
    selected_guest_ids=""
    if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
      TARGET_SELECTION_ALLOWS update "host:$HOST_NODE" "$UU_FILTER_ELIGIBLE_IDS" || host_selected=false
      [[ "$host_selected" == true && "$WITH_HOST" == true ]] && host_action_selected=true
      if [[ "$WITH_LXC" == true || "$WITH_VM" == true ]]; then
        if [[ "$guest_inventory_rc" -ne 0 ]]; then
          printf 'Could not safely determine selected guests for cluster node %s; refusing remote dispatch.\n' \
            "$HOST_NODE" >&2
          UPDATE_FAILURE=true
          TARGET_SELECTION_RUNTIME_ERROR=true
          continue
        fi
        selected_guest_pairs=$(TARGET_SELECTION_SELECTED_GUESTS_FOR_NODE update "$HOST_NODE" \
          "$guest_resources_json" "$WITH_LXC" "$WITH_VM") || {
          printf 'Could not safely evaluate update selection for cluster node %s; refusing remote dispatch.\n' \
            "$HOST_NODE" >&2
          UPDATE_FAILURE=true
          TARGET_SELECTION_RUNTIME_ERROR=true
          continue
        }
        for selected_guest in $selected_guest_pairs; do
          selected_guest_ids+="${selected_guest%%:*} "
        done
        selected_guest_ids="${selected_guest_ids% }"
      fi
      if [[ "$host_action_selected" != true && -z "$selected_guest_ids" ]]; then
        printf '⏩ No selected update targets on node %s; leaving its status unchanged.\n' "$HOST_NODE"
        continue
      fi
    else
      host_action_selected=true
    fi
    [[ "$host_action_selected" == true ]] || export UU_INTERNAL_SKIP_HOST_TARGET=true
    export UU_SELECTED_GUEST_TARGETS="$selected_guest_ids"
    export UU_SELECTED_GUEST_KINDS="${selected_guest_pairs// /,}"
    required_nodes=$((required_nodes + 1))
    INTERNAL_SSH_RESOLVE_NODE "$HOST_NODE" "$HOST" "$SSH_PORT" || { UPDATE_FAILURE=true; continue; }
    [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || { UPDATE_FAILURE=true; continue; }
    HOST="${INTERNAL_SSH_HOST:-$HOST}"; SSH_PORT="${INTERNAL_SSH_PORT:-$SSH_PORT}"; INTERNAL_SSH_USE_IDENTITY
    # Check if Host/Node is available
    if ssh -q -p "$SSH_PORT" "$HOST" test >/dev/null 2>&1; [ $? -eq 255 ]; then
      echo -e "⏩ ${OR:-}Skip Host${CL:-} : ${GN:-}$HOST${CL:-} ${OR:-}- can't connect${CL:-}\n"
      UPDATE_FAILURE=true
    else
      UPDATE_HOST "$HOST"
      local host_update_rc=$?
      if [[ "$host_update_rc" -eq "${UPDATE_WARNING_RC:-10}" ]]; then
        UPDATE_WARNING=true
        UPDATE_RESULT_RECORDED=true
      elif [[ "$host_update_rc" -ne 0 ]]; then
        UPDATE_FAILURE=true
      else
        # The per-node run records its own result and fails closed when it
        # cannot (UPDATE_FINAL_RC), so exit 0 or 10 means a result exists.
        UPDATE_RESULT_RECORDED=true
      fi
      unset UU_INTERNAL_SKIP_HOST_TARGET
    fi
    unset UU_SELECTED_GUEST_TARGETS UU_SELECTED_GUEST_KINDS
  done
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true && "$required_nodes" -eq 0 &&
    "$UPDATE_FAILURE" != true && "$SAFETY_FAILURE" != true ]]; then
    UPDATE_SELECTION_NOOP=true
  fi
}

# Host Update
UPDATE_HOST () {
  HOST=$1
  local host_node="${HOST_NODE:-}" local_node
  local remote_update_env="" remote_handoff_env="" selected_scope_env=""
  local remote_operation_id=""
  local remote_status_scope=host remote_selected_targets="" remote_selected_kinds=""
  local remote_workspace="" remote_job_unit="" remote_state_dir=""
  local remote_started_at="" remote_finished_at="" remote_state="" remote_workspace_setup=""
  local remote_finalize_command="" remote_handoff_rc=0
  local controller_status_context_file="" expected_scope_env="" context_exporter="" context_export_rc=0
  local apt_count_file rpm_count_file package_count_file product_metadata_file source
  local selected_pair selected_id selected_kind expected_kind previous_id index
  local -a selected_pairs=() selected_ids=()
  [[ "${UU_INTERNAL_SKIP_HOST_TARGET:-false}" == true ]] && remote_update_env="UU_INTERNAL_SKIP_HOST_TARGET=true "
  if [[ "${UU_INTERNAL_SKIP_HOST_TARGET:-false}" == true ]]; then
    remote_status_scope=selected-guests
    remote_selected_targets="${UU_SELECTED_GUEST_TARGETS:-}"
    remote_selected_kinds="${UU_SELECTED_GUEST_KINDS:-}"
    [[ -n "$remote_selected_targets" ]] || {
      printf 'Remote host dispatch has no selected guest targets; refusing an empty worker run.\n' >&2
      return 46
    }
    [[ -n "$remote_selected_kinds" ]] || {
      printf 'Remote guest dispatch has no validated target types; refusing the handoff.\n' >&2
      return 46
    }
    printf -v selected_scope_env \
      'UU_SELECTED_GUEST_DISPATCH=true UU_SELECTED_GUEST_TARGETS=%q UU_SELECTED_GUEST_KINDS=%q ' \
      "$remote_selected_targets" "$remote_selected_kinds"
    remote_update_env+="$selected_scope_env"
  else
    REQUIRE_PACKAGE_DATA_INVALIDATION || return 1
  fi
  if [[ "${UU_API_ACTION:-}" == update ]]; then
    API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH "$HOST" host proxmox || return $?
  fi
  if [[ -n "${UU_UPDATE_RUN_ID:-}" ]]; then
    printf -v selected_scope_env 'UU_UPDATE_RUN_ID=%q ' "$UU_UPDATE_RUN_ID"
    remote_update_env+="$selected_scope_env"
  fi
  if [[ -z "$host_node" ]]; then
    host_node=$(cluster_target_node_for_host "$HOST") || {
      printf 'Could not determine the canonical node identity for host %s; update aborted.\n' "$HOST" >&2
      return 46
    }
    HOST_NODE="$host_node"
  fi
  if declare -f cluster_target_local_node >/dev/null 2>&1; then
    local_node=$(cluster_target_local_node)
  else
    local_node=$(hostname -s 2>/dev/null || hostname)
  fi
  [[ -n "$local_node" ]] || {
    printf 'Could not determine the local node identity; update aborted.\n' >&2
    return 46
  }
  # The controller's own node is updated by a child process that shares this
  # status file.  Its baseline preflight (UPDATE_HOST_ITSELF) rejects a host
  # record with an active mutation, so the child reserves the host after the
  # preflight and the controller must not reserve it first.
  if [[ "${host_node,,}" != "${local_node,,}" ]]; then
    remote_operation_id=$(STATUS_MODEL_NEW_OPERATION_ID) || return 1
    if [[ "$remote_status_scope" == host ]]; then
      MARK_PACKAGE_DATA_INVALIDATED "host:$host_node" host "$host_node" "$remote_operation_id" || return $?
    else
      REQUIRE_PACKAGE_DATA_INVALIDATION || return 1
      IFS=',' read -r -a selected_ids <<< "$remote_selected_targets"
      IFS=',' read -r -a selected_pairs <<< "$remote_selected_kinds"
      [[ "${#selected_ids[@]}" -gt 0 && "${#selected_ids[@]}" -eq "${#selected_pairs[@]}" ]] || {
        printf 'Remote guest dispatch identity list is inconsistent; refusing the handoff.\n' >&2
        return 46
      }
      declare -F cluster_target_resolve >/dev/null 2>&1 || {
        printf 'Remote guest dispatch cannot verify target identities; refusing the handoff.\n' >&2
        return 46
      }
      for ((index=0; index<${#selected_ids[@]}; index++)); do
        selected_id="${selected_ids[$index]}"
        selected_pair="${selected_pairs[$index]}"
        [[ "$selected_pair" =~ ^([0-9]+):(lxc|vm)$ ]] || {
          printf 'Remote guest dispatch contains an invalid target type; refusing the handoff.\n' >&2
          return 46
        }
        [[ "${BASH_REMATCH[1]}" == "$selected_id" ]] || {
          printf 'Remote guest dispatch identity list does not match; refusing the handoff.\n' >&2
          return 46
        }
        selected_kind="${BASH_REMATCH[2]}"
        for previous_id in "${selected_ids[@]:0:index}"; do
          [[ "$previous_id" != "$selected_id" ]] || {
            printf 'Remote guest dispatch contains a duplicate target; refusing the handoff.\n' >&2
            return 46
          }
        done
        cluster_target_resolve "$selected_id" || {
          printf 'Remote guest identity could not be resolved for %s; refusing the handoff.\n' "$selected_id" >&2
          return 46
        }
        expected_kind=container
        [[ "$selected_kind" != vm ]] || expected_kind=vm
        [[ "$CLUSTER_TARGET_NODE" == "$host_node" && "$CLUSTER_TARGET_KIND" == "$expected_kind" ]] || {
          printf 'Remote guest identity changed for %s; refusing the handoff.\n' "$selected_id" >&2
          return 46
        }
      done
      for selected_pair in "${selected_pairs[@]}"; do
        selected_id="${selected_pair%%:*}"
        selected_kind="${selected_pair#*:}"
        MARK_PACKAGE_DATA_INVALIDATED "$selected_id" "$selected_kind" "$host_node" "$remote_operation_id" || return $?
      done
    fi
  fi
  if [[ "${host_node,,}" != "${local_node,,}" ]]; then
    remote_workspace="/tmp/ultimate-updater-update-node-$$-$RANDOM-$RANDOM"
    remote_job_unit="ultimate-updater-update-node-${HOST_NODE:-remote}-$$-$RANDOM"
    remote_state_dir="${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}"
    remote_started_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    printf -v remote_handoff_env \
      'UU_LOCAL_FILES=%q LOCAL_FILES=%q UU_JOB_WORK_DIR=%q UU_TEMP_STATE_DIR=%q UU_CHECK_OUTPUT_FILE=%q UU_MAIL_OUTPUT_FILE=%q UU_JOB_LOG_FILE=%q UU_JOB_ERROR_LOG_FILE=%q UU_JOB_RUNTIME_ACTIVE=true UU_JOB_RUNTIME_MANAGED=true UU_REMOTE_NODE_HANDOFF=true UU_REMOTE_WORK_DIR=%q UU_REMOTE_STATE_DIR=%q UU_REMOTE_JOB_UNIT=%q STATUS_MODEL_NODE=%q WELCOME_SCREEN=true ' \
      "$remote_workspace" "$remote_workspace" "$remote_workspace" "$remote_workspace/temp" \
      "$remote_workspace/check-output" "$remote_workspace/mail-output" \
      "$remote_workspace/update.log" "$remote_workspace/error.log" \
      "$remote_workspace" "$remote_state_dir" "$remote_job_unit" "$host_node"
    printf -v expected_scope_env \
      'UU_API_EXPECTED_TARGET_NODE=%q UU_API_EXPECTED_TARGET_LOCAL=remote ' "$host_node"
    remote_update_env+="$expected_scope_env"
    if [[ "${UU_API_ACTION:-}" == update ]]; then
      remote_update_env+='UU_API_ACTION=update UU_NONINTERACTIVE=true UU_API_REBOOT_ALLOWED=false '
      printf -v expected_scope_env \
        'UU_API_EXPECTED_TARGET_ID=%q UU_API_EXPECTED_TARGET_KIND=host ' "host:$host_node"
      remote_update_env+="$expected_scope_env"
    elif [[ "${UU_NONINTERACTIVE:-false}" == true ]]; then
      remote_update_env+='UU_NONINTERACTIVE=true '
    fi
    printf -v operation_env 'UU_PACKAGE_MUTATION_OPERATION_ID=%q ' "$remote_operation_id"
    remote_update_env+="$operation_env"
    printf -v remote_workspace_setup \
      'umask 077; mkdir -- %q || exit $?; if mkdir -p -- %q %q %q && chmod 0700 -- %q %q %q; then exit 0; else rc=$?; rm -rf -- %q; exit "$rc"; fi' \
      "$remote_workspace" "$remote_workspace/temp" "$remote_workspace/exit" "$remote_state_dir" \
      "$remote_workspace" "$remote_workspace/temp" "$remote_workspace/exit" "$remote_workspace"
    if ! ssh -q -p "$SSH_PORT" "$HOST" "$remote_workspace_setup"; then
      printf 'Could not create a private remote updater workspace for %s; update handoff aborted.\n' "$HOST" >&2
      UPDATE_FAILURE=true
      return 6
    fi
    scp "$0" "$HOST:$remote_workspace/update.sh"
    scp "$LOCAL_FILES/update-extras.sh" "$HOST:$remote_workspace/update-extras.sh"
    scp "$LOCAL_FILES/update.conf" "$HOST:$remote_workspace/update.conf"
    if [[ -f $LOCAL_FILES/update.conf.dist ]]; then
      scp "$LOCAL_FILES/update.conf.dist" "$HOST:$remote_workspace/update.conf.dist"
    fi
    apt_count_file="$LOCAL_FILES/apt-count.py"
    apt_count_shell_file="$LOCAL_FILES/apt-count.sh"
    rpm_count_file="$LOCAL_FILES/rpm-count.py"
    package_count_file="$LOCAL_FILES/package-count.sh"
    product_metadata_file="$LOCAL_FILES/product-metadata.sh"
    [[ -f "$apt_count_file" ]] || apt_count_file="$SCRIPT_DIR/apt-count.py"
    [[ -f "$apt_count_shell_file" ]] || apt_count_shell_file="$SCRIPT_DIR/apt-count.sh"
    [[ -f "$rpm_count_file" ]] || rpm_count_file="$SCRIPT_DIR/rpm-count.py"
    [[ -f "$package_count_file" ]] || package_count_file="$SCRIPT_DIR/package-count.sh"
    [[ -f "$product_metadata_file" ]] || product_metadata_file="$SCRIPT_DIR/product-metadata.sh"
    if [[ ! -f "$product_metadata_file" ]]; then
      ssh -q -p "$SSH_PORT" "$HOST" "rm -rf -- $(printf '%q' "$remote_workspace")" >/dev/null 2>&1 || true
      echo "Could not stage product metadata for remote host $HOST" >&2
      return 6
    fi
    for source in "$LOCAL_FILES/check-updates.sh" "$LOCAL_FILES/status-model.sh" \
      "$apt_count_file" "$apt_count_shell_file" "$rpm_count_file" "$package_count_file" \
      "$product_metadata_file"; do
      [[ -f "$source" ]] || continue
      scp "$source" "$HOST:$remote_workspace/$(basename -- "$source")"
    done
    if [[ -f "$LOCAL_FILES/notification-apprise.py" ]]; then
      scp "$LOCAL_FILES/notification-apprise.py" "$HOST:$remote_workspace/notification-apprise.py"
    fi
    if [[ -d "$LOCAL_FILES/VMs" ]]; then
      scp -r "$LOCAL_FILES/VMs/" "$HOST:$remote_workspace/"
    fi
    if [[ -f $LOCAL_FILES/tag-filter.sh ]]; then
      scp "$LOCAL_FILES/tag-filter.sh" "$HOST:$remote_workspace/tag-filter.sh"
    fi
    if [[ -f "$LOCAL_FILES/target-selection.sh" ]]; then
      scp "$LOCAL_FILES/target-selection.sh" "$HOST:$remote_workspace/target-selection.sh"
    fi
    if [[ "$USE_INTERNAL_TARGET_SELECTION" == true && -f "${UU_TARGET_SELECTION_FILE:-$LOCAL_FILES/target-selection.json}" ]]; then
      scp "${UU_TARGET_SELECTION_FILE:-$LOCAL_FILES/target-selection.json}" "$HOST:$remote_workspace/target-selection.json"
    fi
    if [[ -f "$LOCAL_FILES/target-runtime.sh" ]]; then
      scp "$LOCAL_FILES/target-runtime.sh" "$HOST:$remote_workspace/target-runtime.sh"
    fi
    if [[ -f "$LOCAL_FILES/internal-ssh.sh" ]]; then
      scp "$LOCAL_FILES/internal-ssh.sh" "$HOST:$remote_workspace/internal-ssh.sh"
    fi
    if [[ -f "$LOCAL_FILES/cluster-target.sh" ]]; then
      scp "$LOCAL_FILES/cluster-target.sh" "$HOST:$remote_workspace/cluster-target.sh"
    fi
    if [[ -f "$LOCAL_FILES/qga-guest-exec.sh" ]]; then
      scp "$LOCAL_FILES/qga-guest-exec.sh" "$HOST:$remote_workspace/qga-guest-exec.sh"
    fi
    for source in "$LOCAL_FILES/exit/error.sh" "$LOCAL_FILES/exit/passed.sh"; do
      [[ -f "$source" ]] || continue
      scp "$source" "$HOST:$remote_workspace/exit/$(basename -- "$source")"
    done
    if [[ "$remote_status_scope" == selected-guests || "$remote_status_scope" == host ]]; then
      if [[ "$remote_status_scope" == selected-guests ]]; then
        context_exporter=STATUS_MODEL_EXPORT_PACKAGE_MUTATION_CONTEXTS
      else
        context_exporter=STATUS_MODEL_EXPORT_REMOTE_NODE_TASK_CONTEXT
      fi
      declare -F "$context_exporter" >/dev/null 2>&1 || {
        printf 'Controller task-reconciliation context export is unavailable; refusing remote dispatch.\n' >&2
        ssh -q -p "$SSH_PORT" "$HOST" \
          "rm -rf -- $(printf '%q' "$remote_workspace")" >/dev/null 2>&1 || true
        UPDATE_FAILURE=true
        return 46
      }
      controller_status_context_file=$(mktemp /tmp/uu-controller-mutation-context.XXXXXX) || {
        printf 'Could not create a private controller mutation context.\n' >&2
        ssh -q -p "$SSH_PORT" "$HOST" \
          "rm -rf -- $(printf '%q' "$remote_workspace")" >/dev/null 2>&1 || true
        UPDATE_FAILURE=true
        return 1
      }
      chmod 600 "$controller_status_context_file" || {
        rm -f -- "$controller_status_context_file"
        ssh -q -p "$SSH_PORT" "$HOST" \
          "rm -rf -- $(printf '%q' "$remote_workspace")" >/dev/null 2>&1 || true
        UPDATE_FAILURE=true
        return 1
      }
      if [[ "$remote_status_scope" == selected-guests ]]; then
        if STATUS_MODEL_FILE="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}" \
          "$context_exporter" "$host_node" "$remote_operation_id" \
          "${selected_pairs[@]}" > "$controller_status_context_file"; then
          context_export_rc=0
        else
          context_export_rc=$?
        fi
      else
        if STATUS_MODEL_FILE="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}" \
          "$context_exporter" "$host_node" "$remote_operation_id" \
          > "$controller_status_context_file"; then
          context_export_rc=0
        else
          context_export_rc=$?
        fi
      fi
      if [[ "$context_export_rc" -ne 0 ]]; then
        rm -f -- "$controller_status_context_file"
        ssh -q -p "$SSH_PORT" "$HOST" \
          "rm -rf -- $(printf '%q' "$remote_workspace")" >/dev/null 2>&1 || true
        printf 'Controller task-reconciliation context is invalid for remote node %s; refusing dispatch.\n' \
          "$host_node" >&2
        UPDATE_FAILURE=true
        return 46
      fi
      if ! scp -q "$controller_status_context_file" \
        "$HOST:$remote_workspace/controller-status-context.json"; then
        rm -f -- "$controller_status_context_file"
        ssh -q -p "$SSH_PORT" "$HOST" \
          "rm -rf -- $(printf '%q' "$remote_workspace")" >/dev/null 2>&1 || true
        printf 'Could not transfer controller mutation context to %s; refusing remote dispatch.\n' \
          "$host_node" >&2
        UPDATE_FAILURE=true
        return 6
      fi
      rm -f -- "$controller_status_context_file"
    fi
  fi
  if EFFECTIVE_HEADLESS; then
    ssh -q -p "$SSH_PORT" "$HOST" "${remote_update_env}${remote_handoff_env}bash -s" < "$0" -- "-s -c host"
    REMOTE_UPDATE_STATUS=$?
  elif [[ "$WELCOME_SCREEN" == true ]]; then
    ssh -q -p "$SSH_PORT" "$HOST" "${remote_update_env}${remote_handoff_env}bash -s" < "$0" -- "-c -w host"
    REMOTE_UPDATE_STATUS=$?
  else
    ssh -q -p "$SSH_PORT" "$HOST" "${remote_update_env}${remote_handoff_env}bash -s" < "$0" -- "-c host"
    REMOTE_UPDATE_STATUS=$?
  fi
  if [[ "${host_node,,}" != "${local_node,,}" ]]; then
    if [[ -n "$remote_workspace" ]]; then
      remote_finished_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
      if [[ "$REMOTE_UPDATE_STATUS" -eq 0 ]]; then
        remote_state=completed
      elif [[ "$REMOTE_UPDATE_STATUS" -eq "${UPDATE_WARNING_RC:-10}" ]]; then
        remote_state=completed_with_warnings
      else
        remote_state=failed
      fi
      printf -v remote_finalize_command \
        'set -e; [[ -s %q/status.json ]] || exit 86; printf %q %q > %q/post-update-status.rc; { printf %q %q; printf %q %q; printf %q %q; printf %q %q; printf %q %q; printf %q %q; printf %q %q; printf %q %q; printf %q %q; printf %q %q; } > %q/%q.state' \
        "$remote_workspace" \
        '%s\n' "$REMOTE_UPDATE_STATUS" "$remote_workspace" \
        '%s\n' schema_version=1 \
        '%s\n' "unit=$remote_job_unit" \
        '%s\n' "target=node-${host_node}" \
        '%s\n' "state=$remote_state" \
        '%s\n' "started_at=$remote_started_at" \
        '%s\n' "finished_at=$remote_finished_at" \
        '%s\n' "exit_code=$REMOTE_UPDATE_STATUS" \
        '%s\n' type=update \
        '%s\n' source=remote \
        '%s\n' interactive=false \
        "$remote_state_dir" "$remote_job_unit"
      if ! ssh -q -p "$SSH_PORT" "$HOST" "$remote_finalize_command"; then
        remote_handoff_rc=1
      elif [[ -x "$LOCAL_FILES/job-runner.sh" ]] &&
        ! "$LOCAL_FILES/job-runner.sh" record-remote "$remote_job_unit" \
          "node-${host_node}" "$host_node" "$HOST" "$SSH_PORT" "$remote_workspace" \
          "$remote_operation_id" "$remote_status_scope" "$remote_selected_targets"; then
        remote_handoff_rc=1
      fi
      if [[ "$remote_handoff_rc" -ne 0 ]]; then
        echo -e "${RD:-}⚠ Could not register structured remote update result for $HOST${CL:-}" >&2
        UPDATE_FAILURE=true
      fi
    fi
    # Collect the updated welcome-screen state from the remote node using the
    # already trusted controller -> node SSH direction. Requiring the remote
    # node to initiate a reverse SCP can fail when the controller host key is
    # not present in the remote root user's known_hosts.
    if [[ "$WELCOME_SCREEN" == true && -n "$remote_workspace" ]] &&
      ssh -q -p "$SSH_PORT" "$HOST" "test -s $(printf '%q' "$remote_workspace/check-output")" >/dev/null 2>&1; then
      if ! scp "$HOST:$remote_workspace/check-output" "$CHECK_OUTPUT_FILE"; then
        echo -e "${RD:-}⚠ Could not retrieve check-output from remote host $HOST${CL:-}" >&2
      fi
    fi
  fi
  if [[ "${host_node,,}" != "${local_node,,}" ]]; then
    # Keep the controller reservation intact until the validated remote
    # status artifact is imported. STATUS_MODEL_FINISH only releases the
    # matching operation when the worker proves a fresh inactive package
    # result; a failed handback remains invalidated and retryable.
    if [[ "$remote_handoff_rc" -eq 0 && -n "$remote_workspace" && -n "$remote_job_unit" && -x "$LOCAL_FILES/job-runner.sh" ]]; then
      "$LOCAL_FILES/job-runner.sh" reconcile-remote "$remote_job_unit" >/dev/null 2>&1 || true
    fi
  fi
  return "${REMOTE_UPDATE_STATUS:-0}"
}

# shellcheck disable=SC2015
UPDATE_HOST_ITSELF () {
  local host_target pveupdate_rc=0 pveupdate_output="" cleaning_rc=0
  host_target="$(HOST_UPDATE_TARGET_ID)"
  HOST_UPDATE_BASELINE_PREFLIGHT "$host_target" || return 1
  if [[ "${UPDATE_PENDING_BEFORE["$host_target"]-}" == 0 ]]; then
    # Keep the validated zero baseline in the terminal result.  The shared
    # writer converts this explicit success/no-op to skipped with exit 10.
    if [[ -n "${UU_PACKAGE_MUTATION_OPERATION_ID:-}" ]]; then
      # Started by a controller that reserved this node under that operation.
      # The controller can only clear its invalidation from a result that
      # carries the same operation, so run the reservation lifecycle of a
      # real update without the package mutation.
      REQUIRE_PACKAGE_DATA_INVALIDATION || return 1
      MARK_PACKAGE_DATA_INVALIDATED "$host_target" host "${host_target#host:}" || {
        UPDATE_FAILURE=true
        return 1
      }
      MARK_PACKAGE_DATA_MUTATION_COMPLETE "$host_target" host "${host_target#host:}" || {
        UPDATE_FAILURE=true
        return 1
      }
      CHOST="true"
      if [[ "$WELCOME_SCREEN" == true ]]; then
        UPDATE_CHECK || { CHOST=""; return 1; }
      else
        # UPDATE_CHECK only refreshes the package data when the welcome
        # screen is installed.  Without it, refresh through the same
        # read-only host check as the preflight so the record is not left
        # invalidated by the reservation above.
        HOST_UPDATE_BASELINE_PREFLIGHT "$host_target" || { CHOST=""; return 1; }
        RECORD_UPDATE_RESULT "$host_target" success 0 || { CHOST=""; return 1; }
      fi
      CHOST=""
      return 0
    fi
    RECORD_UPDATE_RESULT "$host_target" success 0 || return 1
    return 0
  fi

  # pveupdate refreshes Proxmox's package-update view (including the APT
  # indexes).  Preserve its real result and then collect a new authoritative
  # baseline; the earlier preflight must not be used after that refresh.
  if pveupdate_output=$(timeout 180 pveupdate 2>&1); then
    [[ -z "$pveupdate_output" ]] || printf '%s\n' "$pveupdate_output"
  else
    pveupdate_rc=$?
    printf 'PVEUPDATE_FAILED exit_code=%s\n' "$pveupdate_rc" >&2
    [[ -z "$pveupdate_output" ]] || printf '%s\n' "$pveupdate_output" >&2
    UPDATE_TARGET_OPTIONAL_WARNINGS["$host_target"]=true
    UPDATE_WARNING=true
    UPDATE_WARNING_REAL=true
  fi
  HOST_UPDATE_BASELINE_PREFLIGHT "$host_target" || return 1
  if [[ "${UPDATE_PENDING_BEFORE["$host_target"]-}" == 0 ]]; then
    RECORD_UPDATE_RESULT "$host_target" success 0 || return 1
    return 0
  fi

  REQUIRE_PACKAGE_DATA_INVALIDATION || return 1
  MARK_PACKAGE_DATA_INVALIDATED "$host_target" host "${host_target#host:}" || {
    UPDATE_FAILURE=true
    return 1
  }
  [[ "$pveupdate_rc" -eq 0 ]] && echo -e "${OR:-}--- PVE UPDATE ---${CL:-}"
  if ! DPKG_REPAIR_PREPARE "host:$(hostname -s 2>/dev/null || hostname)" \
      "Proxmox host (no snapshot/backup protection)" DPKG_REPAIR_RUN_LOCAL; then
    ERROR_CODE=1
    ID=$HOSTNAME
    NAME=$HOSTNAME
    ERROR_MSG="${DPKG_REPAIR_ERROR:-DPKG_REPAIR_FAILED}"
    ERROR
    return
  fi
  if EFFECTIVE_HEADLESS; then
    echo -e "\n${OR:-}--- APT UPGRADE HEADLESS ---${CL:-}" && \
    RUN_APT_MUTATION "$host_target" host APT_COMMAND "${DPKG_OPTIONS[@]}" dist-upgrade -y || { ERROR_CODE=$?; GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$host_target" host || true; ID=$HOSTNAME; NAME=$HOSTNAME; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    if [[ $ERROR_CODE != "" ]]; then return; fi
  else
    if [[ "$INCLUDE_PHASED_UPDATES" != "true" ]]; then
      echo -e "\n${OR:-}--- APT UPGRADE ---${CL:-}" && \
      RUN_APT_MUTATION "$host_target" host APT_COMMAND "${DPKG_OPTIONS[@]}" dist-upgrade -y || { ERROR_CODE=$?; GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$host_target" host || true; ID=$HOSTNAME; NAME=$HOSTNAME; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
    else
      echo -e "\n${OR:-}--- APT UPGRADE ---${CL:-}" && \
      RUN_APT_MUTATION "$host_target" host APT_COMMAND "${DPKG_OPTIONS[@]}" -o APT::Get::Always-Include-Phased-Updates=true dist-upgrade -y || { ERROR_CODE=$?; GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$host_target" host || true; ID=$HOSTNAME; NAME=$HOSTNAME; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
    fi
  fi
  echo -e "\n${OR:-}--- APT CLEANING ---${CL:-}"
  if RUN_APT_CLEANING_STEP "$host_target" host autoremove APT_COMMAND --purge autoremove -y; then
    :
  else
    cleaning_rc=$?
  fi
  echo
  if GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$host_target" host; then
    :
  else
    return 124
  fi
  # Complete the local mutation reservation before the post-update check.
  # Without this transition, the status model correctly treats the next
  # observation as having started during an active mutation and rejects the
  # next direct host update with PENDING_BEFORE_INVALID.
  MARK_PACKAGE_DATA_MUTATION_COMPLETE "$host_target" host "${host_target#host:}" || {
    UPDATE_FAILURE=true
    return 1
  }
  if [[ "$cleaning_rc" -ne 0 ]]; then
    CAPTURE_POST_UPDATE_STATUS "$host_target" chost
    if [[ "$POST_UPDATE_STATUS_CAPTURE_RC" -ne 0 ]]; then
      printf 'POST_UPDATE_STATUS_REFRESH_FAILED target=%s exit_code=%s after APT autoremove failure; package freshness remains invalidated.\n' \
        "$host_target" "$POST_UPDATE_STATUS_CAPTURE_RC" >&2
    fi
    RECORD_UPDATE_RESULT "$host_target" failed "$cleaning_rc" "" "" "" "" "" \
      host "${host_target#host:}" || return 1
    return "$cleaning_rc"
  fi
  CHOST="true"
  UPDATE_CHECK
  CHOST=""
}

############################
######## CONTAINER #########
############################

# Container Update Start
CONTAINER_UPDATE_START () {
  local mutation_completed lifecycle_rc
  [[ "${UPDATE_ABORT_AFTER_CURRENT_TARGET:-false}" == true ]] && return 0
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  # Get the list of containers
  CONTAINERS=$(pct list | tail -n +2 | cut -f1 -d' ')
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
    UU_FILTER_SCOPE=update UU_FILTER_ELIGIBLE_IDS="$CONTAINERS" export UU_FILTER_SCOPE UU_FILTER_ELIGIBLE_IDS
  fi
  # Loop through the containers
  for CONTAINER in $CONTAINERS; do
    ERROR_CODE=""
    UPDATE_POST_CHECK_PENDING_TARGET=""
    if [[ "$SINGLE_UPDATE" == true && "$CONTAINER" != "$ONLY" ]]; then
      continue
    elif [[ "${UU_SELECTED_GUEST_DISPATCH:-false}" == true ]] &&
      ! UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS "$CONTAINER" lxc; then
      echo -e "⏩${BL:-} Skipped LXC $CONTAINER: not selected by the controller${CL:-}\\n\\n"
    elif [[ "$SINGLE_UPDATE" != true && "$USE_INTERNAL_TARGET_SELECTION" == true ]] && ! TARGET_SELECTION_ALLOWS update "$CONTAINER" "$CONTAINERS"; then
      echo -e "⏩${BL:-} Skipped LXC $CONTAINER by internal target selection${CL:-}\n\n"
    elif [[ "$SINGLE_UPDATE" != true ]] && guest_id_matches "$EXCLUDED" "$CONTAINER"; then
      echo -e "⏩${BL:-} Skipped LXC $CONTAINER by update filter (excluded)${CL:-}\n\n"
    elif [[ "$SINGLE_UPDATE" != true && "$ONLY" != "" ]] && ! guest_id_matches "$ONLY" "$CONTAINER"; then
      echo -e "⏩${BL:-} Skipped LXC $CONTAINER by update filter (not selected)${CL:-}\n\n"
    elif UPDATE_GUEST_TEMPLATE_PREFLIGHT "$CONTAINER" lxc; then
      :
    else
      if [[ "${UU_API_ACTION:-}" == update ]] &&
        declare -f API_UPDATE_TARGET_IDENTITY_GUARD >/dev/null 2>&1 &&
        ! API_UPDATE_TARGET_IDENTITY_GUARD "$CONTAINER" lxc; then
        UPDATE_FAILURE=true
        continue
      fi
      STATUS=$(pct status "$CONTAINER")
      if [[ "$STATUS" == "status: stopped" && "$STOPPED_CONTAINER" == true ]]; then
        if declare -f UPDATE_TARGET_CAPABILITY_GUARD >/dev/null 2>&1; then
          UPDATE_TARGET_CAPABILITY_GUARD "$CONTAINER" lxc
          capability_rc=$?
          if [[ "$capability_rc" -ne 0 ]]; then
            [[ "$capability_rc" -eq 21 ]] || UPDATE_FAILURE=true
            [[ "$SINGLE_UPDATE" == true && "$capability_rc" -eq 21 ]] && SINGLE_TARGET_EXECUTED=true
            continue
          fi
        fi
        if [[ "${UU_API_ACTION:-}" == update ]]; then
          OS=$(pct config "$CONTAINER" 2>/dev/null | awk '/^ostype/ {print $2; exit}')
          NAME="LXC $CONTAINER"
          if ! API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH "$CONTAINER" lxc "$OS" true; then
            UPDATE_FAILURE=true
            continue
          fi
        fi
        if ! REQUIRE_PACKAGE_DATA_INVALIDATION ||
          ! MARK_PACKAGE_DATA_INVALIDATED "$CONTAINER" lxc; then
          UPDATE_FAILURE=true
          continue
        fi
        # Start the container
        echo -e " ▶${GN:-} Starting LXC ${BL:-}$CONTAINER ${CL:-}"
        if ! RUN_PROXMOX_COMMAND pct start "$CONTAINER"; then
          UPDATE_FAILURE=true
          ERROR_CODE=1; ID=$CONTAINER; NAME="LXC $CONTAINER"
          ERROR_MSG="Could not start LXC $CONTAINER for update"
          ERROR
          MARK_PACKAGE_DATA_MUTATION_COMPLETE "$CONTAINER" lxc || UPDATE_FAILURE=true
          continue
        fi
        WILL_STOP="true"
        echo -e "⏳${GN:-} Waiting for LXC ${BL:-}$CONTAINER${CL:-}${GN:-} to start ${CL:-}"
#        sleep "$LXC_START_DELAY"
        if WAIT_FOR_BOOTUP_LXC; then
          SINGLE_TARGET_EXECUTED=true
          if GUEST_LIFECYCLE_BEGIN lxc "$CONTAINER" stopped true; then
            UPDATE_CONTAINER "$CONTAINER"
            GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$CONTAINER" lxc || true
            if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$CONTAINER" ]] &&
              ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL lxc "$CONTAINER" after_update; then
              GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR" || true
            fi
          else
            lifecycle_rc=$?
            GUEST_LIFECYCLE_ERROR="${GUEST_LIFECYCLE_ERROR:-post_start_probe_failed:$lifecycle_rc}"
            GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR" || true
          fi
          mutation_completed=true
          if [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[lxc:$CONTAINER]-}" ]]; then
            mutation_completed=false
          elif ! MARK_PACKAGE_DATA_MUTATION_COMPLETE "$CONTAINER" lxc; then
            UPDATE_FAILURE=true
            mutation_completed=false
          fi
          if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$CONTAINER" ]]; then
            FINALIZE_GUEST_POST_UPDATE_STATUS "$CONTAINER" ccontainer "$mutation_completed" || UPDATE_FAILURE=true
          fi
          CCONTAINER=""
        else
          ERROR_CODE=$?
          ID=$CONTAINER
          NAME="LXC $CONTAINER"
          ERROR_MSG="LXC $CONTAINER did not become reachable after the boot wait timeout; refusing update"
          GUEST_LIFECYCLE_ERROR=lxc_start_readiness_timeout
          GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR" || true
          MARK_PACKAGE_DATA_MUTATION_COMPLETE "$CONTAINER" lxc || UPDATE_FAILURE=true
        fi
        if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$CONTAINER" ]] &&
          GUEST_LIFECYCLE_MAY_RESTORE_STOPPED lxc "$CONTAINER"; then
          echo -e "⏹ ${GN:-} Shutting down LXC ${BL:-}$CONTAINER ${CL:-}\n\n"
          if ! RESTORE_STOPPED_LXC "$CONTAINER"; then
            UPDATE_FAILURE=true; ERROR_CODE=1; ID=$CONTAINER; NAME="LXC $CONTAINER"
            GUEST_LIFECYCLE_ERROR=lxc_restore_stopped_failed
            GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR" || true
          fi
        else
          if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$CONTAINER" ]]; then
            GUEST_LIFECYCLE_ERROR="${GUEST_LIFECYCLE_ERROR:-lxc_restore_not_safe}"
            GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR" || true
          fi
        fi
        WILL_STOP="false"
      elif [[ "$STATUS" == "status: stopped" && "$STOPPED_CONTAINER" != true ]]; then
        echo -e "⏩${BL:-} Skipped LXC $CONTAINER because stopped containers are disabled${CL:-}\n\n"
        RECORD_INTENTIONAL_SKIP "$CONTAINER" skipped STOPPED_UPDATE_DISABLED "Updates for stopped containers are disabled." || true
        [[ "$SINGLE_UPDATE" == true ]] && SINGLE_TARGET_EXECUTED=true
      elif [[ "$STATUS" == "status: running" && "$RUNNING_CONTAINER" == true ]]; then
        if declare -f UPDATE_TARGET_CAPABILITY_GUARD >/dev/null 2>&1; then
          UPDATE_TARGET_CAPABILITY_GUARD "$CONTAINER" lxc
          capability_rc=$?
          if [[ "$capability_rc" -ne 0 ]]; then
            [[ "$capability_rc" -eq 21 ]] || UPDATE_FAILURE=true
            [[ "$SINGLE_UPDATE" == true && "$capability_rc" -eq 21 ]] && SINGLE_TARGET_EXECUTED=true
            continue
          fi
        fi
        SINGLE_TARGET_EXECUTED=true
        UPDATE_CONTAINER "$CONTAINER"
        GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$CONTAINER" lxc || true
        if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$CONTAINER" ]] &&
          ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL lxc "$CONTAINER" after_update; then
          GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR" || true
        fi
        mutation_completed=true
        if [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[lxc:$CONTAINER]-}" ]]; then
          mutation_completed=false
        elif ! MARK_PACKAGE_DATA_MUTATION_COMPLETE "$CONTAINER" lxc; then
          UPDATE_FAILURE=true
          mutation_completed=false
        fi
        if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$CONTAINER" ]]; then
          FINALIZE_GUEST_POST_UPDATE_STATUS "$CONTAINER" ccontainer "$mutation_completed" || UPDATE_FAILURE=true
          AUTO_REBOOT_GUEST lxc "$CONTAINER" false || UPDATE_FAILURE=true
        fi
        CCONTAINER=""
      elif [[ "$STATUS" == "status: running" && "$RUNNING_CONTAINER" != true ]]; then
        echo -e "⏩${BL:-} Skipped LXC $CONTAINER because running containers are disabled${CL:-}\n\n"
        RECORD_INTENTIONAL_SKIP "$CONTAINER" skipped RUNNING_UPDATE_DISABLED "Updates for running containers are disabled." || true
        [[ "$SINGLE_UPDATE" == true ]] && SINGLE_TARGET_EXECUTED=true
      else
        echo -e "⚠ Can't find status, please report this issue${CL:-}\n\n"
        UPDATE_FAILURE=true
      fi
    fi
    [[ "${UPDATE_ABORT_AFTER_CURRENT_TARGET:-false}" == true ]] && break
  done
  rm -rf "$TEMP_STATE_DIR/temp"
}

# Container Update
UPDATE_CONTAINER () {
  local lifecycle_rc protection_rc=0
  CONTAINER=$1
  UPDATE_POST_CHECK_PENDING_TARGET=""
  CCONTAINER="true"
  echo 'CONTAINER="'"$CONTAINER"'"' > "$TEMP_STATE_DIR/var"
  OS=$(pct config "$CONTAINER" | awk '/^ostype/' - | cut -d' ' -f2)
  if declare -f CAPTURE_UPDATE_PENDING_BEFORE >/dev/null 2>&1; then
    CAPTURE_UPDATE_PENDING_BEFORE "$CONTAINER" lxc \
      "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}"
  fi
  if declare -f UPDATE_TARGET_CAPABILITY_GUARD >/dev/null 2>&1; then
    UPDATE_TARGET_CAPABILITY_GUARD "$CONTAINER" lxc
    local capability_rc=$?
    [[ "$capability_rc" -eq 0 ]] || { CCONTAINER=""; return "$capability_rc"; }
  fi
  if [[ "${GUEST_LIFECYCLE_KIND:-}" != lxc || "${GUEST_LIFECYCLE_TARGET:-}" != "$CONTAINER" ||
    -z "${GUEST_LIFECYCLE_BOOT_MARKER:-}" ]]; then
    GUEST_LIFECYCLE_BEGIN lxc "$CONTAINER" running false || {
      lifecycle_rc=$?
      GUEST_LIFECYCLE_ERROR="${GUEST_LIFECYCLE_ERROR:-initial_probe_failed:$lifecycle_rc}"
      GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR"
      CCONTAINER=""
      return 1
    }
  fi
  NAME=$(pct exec "$CONTAINER" hostname)
  API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH "$CONTAINER" lxc "$OS" || return $?
  REQUIRE_PACKAGE_DATA_INVALIDATION || return 1
  MARK_PACKAGE_DATA_INVALIDATED "$CONTAINER" lxc || return $?
#  if [[ "$OS" =~ centos ]]; then
#    NAME=$(pct exec "$CONTAINER" hostnamectl | grep 'hostname' | tail -n +2 | rev |cut -c -11 | rev)
#  else
#    NAME=$(pct exec "$CONTAINER" hostname)
#  fi
  if [[ "$CHECK_DIST" != true ]]; then
    echo -e "🔄${GN:-} Updating LXC ${BL:-}$CONTAINER${CL:-} : ${GN:-}$NAME${CL:-}\n"
  else
    echo -e "🔄${GN:-} Check dist upgrade for LXC ${BL:-}$CONTAINER${CL:-} : ${GN:-}$NAME${CL:-}"
  fi
  # Check Internet connection
  if [[ "$OS" != alpine ]]; then
    if ! UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_PCT "$CONTAINER"; then
      UPDATE_GUEST_INTERNET_REPORT_FAILURE LXC "$CONTAINER"
      UPDATE_FAILURE=true
      return
    fi
#  elif [[ "$OS" == alpine ]]; then
#    if ! pct exec "$CONTAINER" -- ash -c "$CHECK_URL_EXE -q -c1 $CHECK_URL &>/dev/null"; then
#      echo -e "${OR:-} Internet is not reachable - skip the update${CL:-}\n"
#      return
#    fi
  fi
  # Backup
  if [[ "$CHECK_DIST" != true ]]; then
    echo -e "💾${OR:-} Start Snapshot and/or Backup${CL:-}"
    CONTAINER_BACKUP || protection_rc=$?
    if ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL lxc "$CONTAINER" after_protection; then
      GUEST_LIFECYCLE_ABORT_UPDATE lxc "$CONTAINER" "$GUEST_LIFECYCLE_ERROR"
      CCONTAINER=""
      return 1
    fi
    if [[ "$protection_rc" -ne 0 ]]; then
      SAFETY_FAILURE=true
      ERROR_CODE=1
      ID=$CONTAINER
      ERROR_MSG="Configured snapshot/backup protection failed; LXC update aborted"
      ERROR
      CCONTAINER=""
      return 1
    fi
    echo
  fi
  if SCRIPT_ONLY_ENABLED "$CONTAINER"; then
    GUEST_LIFECYCLE_MUTATION_GUARD || { CCONTAINER=""; return 1; }
    SCRIPT_ONLY_LXC || {
      ERROR_CODE=$?
      ID=$CONTAINER
      ERROR_MSG="${SCRIPT_ONLY_ERROR:-Script-only user scripts failed or were not found}"
      ERROR
    }
    if [[ -z "${ERROR_CODE:-}" ]]; then
      RECORD_UPDATE_RESULT "$CONTAINER" success 0 || return 1
    fi
    CCONTAINER=""
    return
  fi
  # Run dist-upgrade
  if [[ $CHECK_DIST == true && $OS =~ debian ]]; then
    DIST_UPGRADE
    local dist_result=$?
    if declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
      if [[ $dist_result -eq 0 ]]; then
        RECORD_UPDATE_RESULT "$CONTAINER" success 0 || return 1
      else
        RECORD_UPDATE_RESULT "$CONTAINER" failed "$dist_result" || return 1
      fi
    fi
    return "$dist_result"
  elif [[ "$CHECK_DIST" == true ]]; then
    echo -e "${OR:-} ❌ Distribution not supported\n${CL:-}"
    RECORD_UPDATE_RESULT "$CONTAINER" unsupported 21 || return 1
    return 0
  fi
  # Run update
  # shellcheck disable=SC2015
  if [[ "${OS,,}" =~ ubuntu|debian|devuan ]]; then
    echo -e "${OR:-}--- APT UPDATE ---${CL:-}"
    # Check APT in Container for Unifi before update
    if pct exec "$CONTAINER" -- bash -c "grep -rnw /etc/apt -e unifi >/dev/null 2>&1"; then
      UNIFI="true"
      # --allow-releaseinfo-change needed because Unifi regularly changes repository metadata between versions
      RUN_UPDATE_COMMAND pct exec "$CONTAINER" -- bash -c "$(APT_FRONTEND_PREFIX)timeout $APT_INDEX_REFRESH_TIMEOUT apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT update --allow-releaseinfo-change" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    else
      RUN_UPDATE_COMMAND pct exec "$CONTAINER" -- bash -c "$(APT_FRONTEND_PREFIX)timeout $APT_INDEX_REFRESH_TIMEOUT apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT update" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    fi
    if [[ $ERROR_CODE != "" ]]; then return; fi

    # apt-count reads the package lists and does not refresh them itself.  A
    # stopped guest can therefore legitimately have a zero pre-update count
    # while the first apt-get update discovers real upgrades.  Refresh the
    # index before the authoritative baseline check so pending_before describes
    # the same repository view that the following mutation will use.
    if ! declare -F CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE >/dev/null 2>&1 ||
      ! CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE "$CONTAINER" lxc \
        "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}"; then
      # Do not let the pre-refresh controller handoff masquerade as the
      # authoritative baseline when the fresh observation failed.
      UPDATE_PENDING_BEFORE["$CONTAINER"]=""
      UU_UPDATE_PENDING_BEFORE_TARGET="$CONTAINER"
      UU_UPDATE_PENDING_BEFORE=""
      ERROR_CODE=96
      ID=$CONTAINER
      NAME="LXC $CONTAINER"
      ERROR_MSG="PENDING_BEFORE_UNAVAILABLE: fresh package baseline could not be collected after apt index refresh for LXC $CONTAINER"
      RECORD_UPDATE_RESULT "$CONTAINER" failed 96 || true
      ERROR
      return 96
    fi
    if ! DPKG_REPAIR_PREPARE "lxc:$CONTAINER" "LXC $CONTAINER" DPKG_REPAIR_RUN_LXC "$CONTAINER"; then
      SAFETY_FAILURE=true
      ERROR_CODE=1
      ID=$CONTAINER
      ERROR_MSG="${DPKG_REPAIR_ERROR:-DPKG_REPAIR_FAILED}"
      ERROR
      return 1
    fi
    # Check END
    if EFFECTIVE_HEADLESS; then
      echo -e "\n${OR:-}--- APT UPGRADE HEADLESS ---${CL:-}"
      RUN_APT_MUTATION "$CONTAINER" lxc pct exec "$CONTAINER" -- bash -c "$(APT_FRONTEND_PREFIX)apt-get $DPKG_OPTIONS_STRING dist-upgrade -y" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
      UNIFI=""
      if [[ $ERROR_CODE != "" ]]; then return; fi
    elif [[ "$UNIFI" == true ]]; then
      echo -e "\n${OR:-}--- APT UPGRADE HEADLESS (Unifi) ---${CL:-}"
      # Use --force-confdef/--force-confold to suppress Unifi interactive prompts
      RUN_APT_MUTATION "$CONTAINER" lxc pct exec "$CONTAINER" -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get $DPKG_OPTIONS_STRING dist-upgrade -y" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
      UNIFI=""
      if [[ $ERROR_CODE != "" ]]; then return; fi
    else
      echo -e "\n${OR:-}--- APT UPGRADE ---${CL:-}"
      if [[ "$INCLUDE_PHASED_UPDATES" != "true" ]]; then
        RUN_APT_MUTATION "$CONTAINER" lxc pct exec "$CONTAINER" -- bash -c "$(APT_FRONTEND_PREFIX)apt-get $DPKG_OPTIONS_STRING dist-upgrade -y" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
      else
        RUN_APT_MUTATION "$CONTAINER" lxc pct exec "$CONTAINER" -- bash -c "$(APT_FRONTEND_PREFIX)apt-get $DPKG_OPTIONS_STRING -o APT::Get::Always-Include-Phased-Updates=true dist-upgrade -y" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
      fi
    fi
      QUEUE_GUEST_POST_UPDATE_CHECK "$CONTAINER"
      echo -e "\n${OR:-}--- APT CLEANING ---${CL:-}"
      if RUN_APT_CLEANING_STEP "$CONTAINER" lxc autoremove \
        pct exec "$CONTAINER" -- bash -c "$(APT_FRONTEND_PREFIX)apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT --purge autoremove -y"; then
        :
      else
        local cleaning_rc=$?
        return "$cleaning_rc"
      fi
      if RUN_APT_CLEANING_STEP "$CONTAINER" lxc autoclean \
        pct exec "$CONTAINER" -- bash -c "$(APT_FRONTEND_PREFIX)apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT autoclean -y"; then
        :
      else
        local cleaning_rc=$?
        return "$cleaning_rc"
      fi
      RUN_GUEST_EXTRA_UPDATES "$CONTAINER"
      TRIM_FILESYSTEM || return $?
  elif [[ "$OS" =~ fedora ]]; then
    echo -e "\n${OR:-}--- DNF UPGRATE ---${CL:-}"
    REFRESH_GUEST_PACKAGE_BASELINE "$CONTAINER" lxc dnf pct \
      "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
    RUN_UPDATE_COMMAND pct exec "$CONTAINER" -- bash -c "dnf -y upgrade" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    if [[ $ERROR_CODE != "" ]]; then return; fi
    echo -e "\n${OR:-}--- DNF CLEANING ---${CL:-}"
    RUN_UPDATE_COMMAND pct exec "$CONTAINER" -- bash -c "dnf -y autoremove" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    if [[ $ERROR_CODE != "" ]]; then return; fi
    RUN_GUEST_EXTRA_UPDATES "$CONTAINER"
    TRIM_FILESYSTEM || return $?
    QUEUE_GUEST_POST_UPDATE_CHECK "$CONTAINER"
  elif [[ "$OS" =~ archlinux ]]; then
    echo -e "${OR:-}--- PACMAN UPDATE ---${CL:-}"
    # Keep pacman -Su semantics: never refresh sync databases without a full
    # system upgrade. Capture a fresh count from the database that -Su will use.
    CAPTURE_GUEST_UPDATE_BASELINE "$CONTAINER" lxc \
      "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
    RUN_UPDATE_COMMAND pct exec "$CONTAINER" -- bash -c "$PACMAN_ENVIRONMENT pacman -Su --noconfirm" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    if [[ $ERROR_CODE != "" ]]; then return; fi
    RUN_GUEST_EXTRA_UPDATES "$CONTAINER"
    TRIM_FILESYSTEM || return $?
    QUEUE_GUEST_POST_UPDATE_CHECK "$CONTAINER"
  elif [[ "$OS" =~ alpine ]]; then
    echo -e "${OR:-}--- APK UPDATE ---${CL:-}"
    REFRESH_GUEST_PACKAGE_BASELINE "$CONTAINER" lxc apk pct \
      "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
    RUN_UPDATE_COMMAND pct exec "$CONTAINER" -- ash -c "apk upgrade" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    if [[ $ERROR_CODE != "" ]]; then return; fi
    if [[ "$WILL_STOP" != true ]]; then echo; fi
    echo
    QUEUE_GUEST_POST_UPDATE_CHECK "$CONTAINER"
  elif [[ "$OS" =~ centos ]]; then
    echo -e "${OR:-}--- YUM UPDATE ---${CL:-}"
    REFRESH_GUEST_PACKAGE_BASELINE "$CONTAINER" lxc yum pct \
      "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
    RUN_UPDATE_COMMAND pct exec "$CONTAINER" -- bash -c "yum -y update" || { ERROR_CODE=$?; ID=$CONTAINER; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
    if [[ $ERROR_CODE != "" ]]; then return; fi
    RUN_GUEST_EXTRA_UPDATES "$CONTAINER"
    TRIM_FILESYSTEM || return $?
    QUEUE_GUEST_POST_UPDATE_CHECK "$CONTAINER"
  else
    echo -e "${OR:-}The system could not be idetified.${CL:-}"
    RECORD_UPDATE_RESULT "$CONTAINER" unsupported 21 || return 1
  fi
  if [[ "${UPDATE_RESULT_TARGET:-}" != "$CONTAINER" &&
    "$UPDATE_POST_CHECK_PENDING_TARGET" != "$CONTAINER" ]]; then
    RECORD_UPDATE_RESULT "$CONTAINER" success 0 || return 1
  fi
  CCONTAINER=""
}

############################
########### VM #############
############################

# VM Update Start
VM_UPDATE_START () {
  local mutation_completed lifecycle_rc
  [[ "${UPDATE_ABORT_AFTER_CURRENT_TARGET:-false}" == true ]] && return 0
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  local vm_internal_ssh_state
  # Get the list of VMs
  VMS=$(qm list | tail -n +2 | cut -c -10)
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
    UU_FILTER_SCOPE=update UU_FILTER_ELIGIBLE_IDS="$VMS" export UU_FILTER_SCOPE UU_FILTER_ELIGIBLE_IDS
  fi
  # Loop through the VMs
  for VM in $VMS; do
    UPDATE_POST_CHECK_PENDING_TARGET=""
    vm_internal_ssh_state=3
    if declare -f INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
      if INTERNAL_SSH_TARGET_STATE vm "$VM"; then
        vm_internal_ssh_state=0
      else
        vm_internal_ssh_state=$?
      fi
    fi
    if [[ "$SINGLE_UPDATE" == true && "$VM" != "$ONLY" ]]; then
      continue
    elif [[ "${UU_SELECTED_GUEST_DISPATCH:-false}" == true ]] &&
      ! UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS "$VM" vm; then
      echo -e "⏩${BL:-} Skipped VM $VM: not selected by the controller${CL:-}\\n\\n"
    elif [[ "$SINGLE_UPDATE" != true && "$USE_INTERNAL_TARGET_SELECTION" == true ]] && ! TARGET_SELECTION_ALLOWS update "$VM" "$VMS"; then
      echo -e "⏩${BL:-} Skipped VM $VM by internal target selection${CL:-}\n\n"
    elif [[ "$SINGLE_UPDATE" != true ]] && guest_id_matches "$EXCLUDED" "$VM"; then
      echo -e "⏩${BL:-} Skipped VM $VM by update filter (excluded)${CL:-}\n\n"
    elif [[ "$SINGLE_UPDATE" != true && "$ONLY" != "" ]] && ! guest_id_matches "$ONLY" "$VM"; then
      echo -e "⏩${BL:-} Skipped VM $VM by update filter (not selected)${CL:-}\n\n"
    elif UPDATE_GUEST_TEMPLATE_PREFLIGHT "$VM" vm; then
      :
    elif ! QGA_CONFIG_ENABLED "$VM" &&
      ! { [[ "$vm_internal_ssh_state" -ne 1 ]] && [[ -f $LOCAL_FILES/VMs/$VM || "$vm_internal_ssh_state" -eq 0 || "$vm_internal_ssh_state" -eq 2 ]]; }; then
      echo -e "⏩${BL:-} Skipped VM $VM because, QEMU or enabled Internal SSH hasn't initialized${CL:-}\n\n"
      if [[ "${UU_API_ACTION:-}" == update ]] &&
        declare -f API_UPDATE_TARGET_IDENTITY_GUARD >/dev/null 2>&1 &&
        ! API_UPDATE_TARGET_IDENTITY_GUARD "$VM" vm; then
        UPDATE_FAILURE=true
        continue
      fi
      RECORD_INTENTIONAL_SKIP "$VM" skipped NO_SUPPORTED_TRANSPORT "No usable QGA or SSH transport is configured." || true
      [[ "$SINGLE_UPDATE" == true ]] && SINGLE_TARGET_EXECUTED=true
      continue
    else
      if [[ "${UU_API_ACTION:-}" == update ]] &&
        declare -f API_UPDATE_TARGET_IDENTITY_GUARD >/dev/null 2>&1 &&
        ! API_UPDATE_TARGET_IDENTITY_GUARD "$VM" vm; then
        UPDATE_FAILURE=true
        continue
      fi
      STATUS=$(qm status "$VM")
      if [[ "$STATUS" == "status: stopped" && "$STOPPED_VM" == true ]]; then
        # Check if update is possible
        if QGA_CONFIG_ENABLED "$VM" ||
          { [[ "$vm_internal_ssh_state" -ne 1 ]] && [[ -f $LOCAL_FILES/VMs/$VM || "$vm_internal_ssh_state" -eq 0 || "$vm_internal_ssh_state" -eq 2 ]]; }; then
          if declare -f UPDATE_TARGET_CAPABILITY_GUARD >/dev/null 2>&1; then
            UPDATE_TARGET_CAPABILITY_GUARD "$VM" vm
            capability_rc=$?
            if [[ "$capability_rc" -ne 0 ]]; then
              [[ "$capability_rc" -eq 21 ]] || UPDATE_FAILURE=true
              [[ "$SINGLE_UPDATE" == true && "$capability_rc" -eq 21 ]] && SINGLE_TARGET_EXECUTED=true
              continue
            fi
          fi
          if [[ "${UU_API_ACTION:-}" == update ]]; then
            local api_os_hint
            api_os_hint=$(qm config "$VM" 2>/dev/null | awk -F': ' '$1 == "ostype" {print $2; exit}')
            NAME="VM $VM"
            if ! API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH "$VM" vm "$api_os_hint" true; then
              UPDATE_FAILURE=true
              continue
            fi
          fi
          if ! REQUIRE_PACKAGE_DATA_INVALIDATION ||
            ! MARK_PACKAGE_DATA_INVALIDATED "$VM" vm; then
            UPDATE_FAILURE=true
            continue
          fi
          # Start the VM
          echo -e " ▶${GN:-} Starting VM${BL:-} $VM ${CL:-}"
          if ! RUN_PROXMOX_COMMAND qm start "$VM"; then
            UPDATE_FAILURE=true
            ERROR_CODE=1; ID=$VM; NAME="VM $VM"
            ERROR_MSG="Could not start VM $VM for update"
            ERROR
            MARK_PACKAGE_DATA_MUTATION_COMPLETE "$VM" vm || UPDATE_FAILURE=true
            continue
          fi
          WILL_STOP="true"
          START_WAITING="true"
          SINGLE_TARGET_EXECUTED=true
          if GUEST_LIFECYCLE_BEGIN vm "$VM" stopped true; then
            UPDATE_VM "$VM"
            GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$VM" vm || true
          else
            lifecycle_rc=$?
            GUEST_LIFECYCLE_ERROR="${GUEST_LIFECYCLE_ERROR:-post_start_probe_failed:$lifecycle_rc}"
            GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR" || true
          fi
          if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$VM" ]] &&
            ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm "$VM" after_update; then
            GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR" || true
          fi
          mutation_completed=true
          if [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[vm:$VM]-}" ]]; then
            mutation_completed=false
          elif ! MARK_PACKAGE_DATA_MUTATION_COMPLETE "$VM" vm; then
            UPDATE_FAILURE=true
            mutation_completed=false
          fi
          if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$VM" ]]; then
            FINALIZE_GUEST_POST_UPDATE_STATUS "$VM" cvm "$mutation_completed" || UPDATE_FAILURE=true
          fi
          CVM=""
          if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$VM" ]] &&
            GUEST_LIFECYCLE_MAY_RESTORE_STOPPED vm "$VM"; then
            echo -e "⏹ ${GN:-} Shutting down VM${BL:-} $VM ${CL:-}\n\n"
            if ! RESTORE_STOPPED_VM "$VM"; then
              UPDATE_FAILURE=true; ERROR_CODE=1; ID=$VM; NAME="VM $VM"
              GUEST_LIFECYCLE_ERROR=vm_restore_stopped_failed
              GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR" || true
            fi
          elif [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$VM" ]]; then
            GUEST_LIFECYCLE_ERROR="${GUEST_LIFECYCLE_ERROR:-vm_restore_not_safe}"
            GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR" || true
          fi
          WILL_STOP="false"
          START_WAITING="false"
        else
          echo -e "⏩${BL:-} Skipped VM $VM because, QEMU or SSH hasn't initialized${CL:-}\n\n"
        fi
      elif [[ "$STATUS" == "status: stopped" && "$STOPPED_VM" != true ]]; then
        echo -e "⏩${BL:-} Skipped VM $VM because stopped VMs are disabled${CL:-}\n\n"
        RECORD_INTENTIONAL_SKIP "$VM" skipped STOPPED_UPDATE_DISABLED "Updates for stopped VMs are disabled." || true
        [[ "$SINGLE_UPDATE" == true ]] && SINGLE_TARGET_EXECUTED=true
      elif [[ "$STATUS" == "status: running" && "$RUNNING_VM" == true ]]; then
        if declare -f UPDATE_TARGET_CAPABILITY_GUARD >/dev/null 2>&1; then
          UPDATE_TARGET_CAPABILITY_GUARD "$VM" vm
          capability_rc=$?
          if [[ "$capability_rc" -ne 0 ]]; then
            [[ "$capability_rc" -eq 21 ]] || UPDATE_FAILURE=true
            [[ "$SINGLE_UPDATE" == true && "$capability_rc" -eq 21 ]] && SINGLE_TARGET_EXECUTED=true
            continue
          fi
        fi
        SINGLE_TARGET_EXECUTED=true
        UPDATE_VM "$VM"
        GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$VM" vm || true
        if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$VM" ]] &&
          ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm "$VM" after_update; then
          GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR" || true
        fi
        mutation_completed=true
        if [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[vm:$VM]-}" ]]; then
          mutation_completed=false
        elif ! MARK_PACKAGE_DATA_MUTATION_COMPLETE "$VM" vm; then
          UPDATE_FAILURE=true
          mutation_completed=false
        fi
        if [[ "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$VM" ]]; then
          FINALIZE_GUEST_POST_UPDATE_STATUS "$VM" cvm "$mutation_completed" || UPDATE_FAILURE=true
          AUTO_REBOOT_GUEST vm "$VM" false || UPDATE_FAILURE=true
        fi
        CVM=""
      elif [[ "$STATUS" == "status: running" && "$RUNNING_VM" != true ]]; then
        echo -e "⏩${BL:-} Skipped VM $VM because running VMs are disabled${CL:-}\n\n"
        RECORD_INTENTIONAL_SKIP "$VM" skipped RUNNING_UPDATE_DISABLED "Updates for running VMs are disabled." || true
        [[ "$SINGLE_UPDATE" == true ]] && SINGLE_TARGET_EXECUTED=true
      else
        echo -e "⚠ Can't find status, please report this issue${CL:-}\n\n"
        UPDATE_FAILURE=true
      fi
    fi
    [[ "${UPDATE_ABORT_AFTER_CURRENT_TARGET:-false}" == true ]] && break
  done
}

# VM Update
# shellcheck disable=SC2015
# apt-get verb for Debian/Ubuntu VMs, shared by the SSH and QEMU Guest Agent
# paths.  Only the exact value true selects dist-upgrade; this is unrelated to
# the -dist-upgrade release upgrade option.
VM_APT_UPGRADE_VERB() {
  if [[ "${VM_DIST_UPGRADE:-false}" == "true" ]]; then
    echo dist-upgrade
  else
    echo upgrade
  fi
}

# apt-count reads the package lists and does not refresh them itself, and a
# running VM is otherwise given the pending count of its last check, which can
# predate packages that appeared since.  After the apt index refresh, take
# pending_before again from a fresh read-only check, as the LXC path does, so a
# VM that is upgraded is not reported as skipped (exit 10, NO_UPDATES_AVAILABLE).
VM_REFRESH_PENDING_BEFORE() {
  if declare -F CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE >/dev/null 2>&1 &&
    CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE "$VM" vm \
      "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}"; then
    return 0
  fi
  # Do not let the pre-refresh controller handoff masquerade as the
  # authoritative baseline when the fresh observation failed.
  UPDATE_PENDING_BEFORE["$VM"]=""
  UU_UPDATE_PENDING_BEFORE_TARGET="$VM"
  UU_UPDATE_PENDING_BEFORE=""
  ERROR_CODE=96
  ID=$VM
  NAME="VM $VM"
  ERROR_MSG="PENDING_BEFORE_UNAVAILABLE: fresh package baseline could not be collected after apt index refresh for VM $VM"
  RECORD_UPDATE_RESULT "$VM" failed 96 || true
  ERROR
  return 96
}

UPDATE_VM () {
  local ssh_profile_configured=false internal_ssh_state=3 api_os_hint="" lifecycle_rc protection_rc=0
  VM=$1
  UPDATE_POST_CHECK_PENDING_TARGET=""
  NAME=$(qm config "$VM" | grep 'name:' | sed 's/name:\s*//')
  CVM="true"
  echo 'VM="'"$VM"'"' > "$TEMP_STATE_DIR/var"
  echo -e "🔄${GN:-} Updating VM ${BL:-}$VM${CL:-} : ${GN:-}$NAME${CL:-}\n"
  if declare -f CAPTURE_UPDATE_PENDING_BEFORE >/dev/null 2>&1; then
    CAPTURE_UPDATE_PENDING_BEFORE "$VM" vm \
      "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}}"
  fi
  if declare -f UPDATE_TARGET_CAPABILITY_GUARD >/dev/null 2>&1; then
    UPDATE_TARGET_CAPABILITY_GUARD "$VM" vm
    local capability_rc=$?
    [[ "$capability_rc" -eq 0 ]] || { CVM=""; return "$capability_rc"; }
  fi
  if [[ "${UU_API_ACTION:-}" == update ]]; then
    api_os_hint=$(qm guest cmd "$VM" get-osinfo 2>/dev/null || true)
    [[ -n "$api_os_hint" ]] || api_os_hint=$(qm config "$VM" 2>/dev/null | awk -F': ' '$1 == "ostype" {print $2; exit}')
    API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH "$VM" vm "$api_os_hint" || { CVM=""; return $?; }
  fi
  if VM_IS_WINDOWS "$VM" && [[ "$WINDOWS_UPDATE_ENABLED" != true ]]; then
    echo -e "⏩${YL:-} Windows update installation skipped for VM $VM: WINDOWS_UPDATE_ENABLED=false${CL:-}\n"
    RECORD_INTENTIONAL_SKIP "$VM" skipped WINDOWS_UPDATES_DISABLED "Windows update installation is disabled." || true
    CVM=""
    return 0
  fi
  if [[ "${GUEST_LIFECYCLE_KIND:-}" != vm || "${GUEST_LIFECYCLE_TARGET:-}" != "$VM" ||
    -z "${GUEST_LIFECYCLE_BOOT_MARKER:-}" ]]; then
    GUEST_LIFECYCLE_BEGIN vm "$VM" running false || {
      lifecycle_rc=$?
      GUEST_LIFECYCLE_ERROR="${GUEST_LIFECYCLE_ERROR:-initial_probe_failed:$lifecycle_rc}"
      GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
      CVM=""
      return 1
    }
  fi
  if [[ "${GUEST_LIFECYCLE_STARTED_BY_JOB:-false}" == true ]] &&
    declare -F CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE >/dev/null 2>&1 &&
    ! CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE "$VM" vm; then
    ERROR_CODE=96
    ID=$VM
    NAME="VM $VM"
    ERROR_MSG="PENDING_BEFORE_UNAVAILABLE: fresh package baseline could not be collected after starting VM $VM"
    RECORD_UPDATE_RESULT "$VM" failed 96 || true
    ERROR
    CVM=""
    return 96
  fi
  REQUIRE_PACKAGE_DATA_INVALIDATION || return 1
  MARK_PACKAGE_DATA_INVALIDATED "$VM" vm || return $?
  # Backup
  echo -e "💾${OR:-} Start Snapshot and/or Backup${CL:-}"
  VM_BACKUP || protection_rc=$?
  if ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm "$VM" after_protection; then
    GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
    CVM=""
    return 1
  fi
  if [[ "$protection_rc" -ne 0 ]]; then
    SAFETY_FAILURE=true
    ERROR_CODE=1
    ID=$VM
    ERROR_MSG="Configured snapshot/backup protection failed; VM update aborted"
    ERROR
    CVM=""
    return 1
  fi
  echo
  if SCRIPT_ONLY_ENABLED "$VM"; then
    GUEST_LIFECYCLE_MUTATION_GUARD || { CVM=""; return 1; }
    SCRIPT_ONLY_VM || {
      ERROR_CODE=$?
      ID=$VM
      ERROR_MSG="${SCRIPT_ONLY_ERROR:-Script-only user scripts failed or were not found}"
      ERROR
    }
    CVM=""
    return
  fi
  # Resolve Internal SSH independently of the legacy VM profile.  The WebUI
  # configuration is the preferred source, while legacy VM files remain a
  # compatible fallback for guests without an Internal SSH entry.
  if [[ -f $LOCAL_FILES/VMs/"$VM" ]]; then
    ssh_profile_configured=true
    IP=$(awk -F'"' '/^IP=/ {print $2}' $LOCAL_FILES/VMs/"$VM")
    USER=$(awk -F'"' '/^USER=/ {print $2}' $LOCAL_FILES/VMs/"$VM")
    USER="${USER:-root}"
    SSH_VM_PORT=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2}' $LOCAL_FILES/VMs/"$VM")
    SSH_VM_PORT="${SSH_VM_PORT:-22}"
    SSH_START_DELAY_TIME=$(awk -F'"' '/^SSH_START_DELAY_TIME=/ {print $2}' $LOCAL_FILES/VMs/"$VM")
    SSH_START_DELAY_TIME="${SSH_START_DELAY_TIME:-45}"
  fi
  if declare -f INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
    if INTERNAL_SSH_TARGET_STATE vm "$VM"; then
      internal_ssh_state=0
    else
      internal_ssh_state=$?
    fi
    case "$internal_ssh_state" in
      0) ssh_profile_configured=true ;;
      1) ssh_profile_configured=false ;;
      2)
        echo -e "${RD:-}  ❌ Invalid Internal SSH configuration for VM $VM: ${INTERNAL_SSH_ERROR:-unable to parse configuration}${CL:-}" >&2
        ERROR_CODE=2
        ID=$VM
        ERROR_MSG="Invalid Internal SSH configuration for VM $VM: ${INTERNAL_SSH_ERROR:-unable to parse configuration}"
        ERROR
        return 2
        ;;
    esac
  fi
  if [[ "${GUEST_LIFECYCLE_VM_TRANSPORT:-}" == qga ]]; then
    UPDATE_VM_QEMU
    return $?
  fi
  if [[ "$ssh_profile_configured" == true ]]; then
    if ! INTERNAL_SSH_RESOLVE_VM "$VM" "${IP:-}" "${USER:-root}" "${SSH_VM_PORT:-22}"; then
      echo -e "${RD:-}  ❌ Could not resolve SSH configuration for VM $VM: ${INTERNAL_SSH_ERROR:-unknown error}${CL:-}" >&2
      ERROR_CODE=2
      ID=$VM
      ERROR_MSG="Could not resolve SSH configuration for VM $VM: ${INTERNAL_SSH_ERROR:-unknown error}"
      ERROR
      return 2
    fi
    if [[ "${INTERNAL_SSH_ENABLED:-true}" != true ]]; then
      UPDATE_VM_QEMU
      return $?
    fi
    IP="${INTERNAL_SSH_HOST:-${IP:-}}"; USER="${INTERNAL_SSH_USER:-${USER:-root}}"; SSH_VM_PORT="${INTERNAL_SSH_PORT:-${SSH_VM_PORT:-22}}"; INTERNAL_SSH_USE_IDENTITY
    if [[ "$START_WAITING" == true ]]; then
      echo -e "⏳${OR:-} Wait for bootup${CL:-}"
      echo -e "ℹ ${OR:-} $SSH_START_DELAY_TIME seconds is set for sleep between tryouts in SSH-VM config file${CL:-}\n"
      if ! WAIT_FOR_BOOTUP_SSH; then
        START_WAITING=false
        if GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm "$VM" transport_fallback qga; then
          UPDATE_VM_QEMU
          return $?
        fi
        GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
        return 1
      fi
    fi
    if ! RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" exit >/dev/null 2>&1; then
      echo -e "${RD:-}  ❌ File for ssh connection found, but not correctly set?\n\
  ${BL:-}Please check SSH Key-Based Authentication${CL:-}\n\
  Infos can be found here:<https://github.com/BassT23/Proxmox/blob/${INSTALLED_BRANCH:-master}/ssh.md>
  Try to use QEMU insead\n"
      START_WAITING=false
      if GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm "$VM" transport_fallback qga; then
        UPDATE_VM_QEMU
      else
        GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
        return 1
      fi
    else
      # Run the selected VM transport for the complete operation.  Windows
      # uses its existing PowerShell/WUA commands through OpenSSH; QGA is only
      # selected above when the bounded SSH probe was unavailable.
      SSH_CONNECTION="true"
      if VM_IS_WINDOWS "$VM"; then
        UPDATE_VM_SSH_WINDOWS
        local windows_rc=$?
        if [[ "$windows_rc" -eq 0 ]]; then
          UPDATE_RESULT_RECORDED=true
          UPDATE_RESULT_TARGET="$VM"
          [[ "${UPDATE_PENDING_BEFORE["$VM"]-}" == 0 ]] && UPDATE_WARNING=true
        fi
        CVM=""
        return "$windows_rc"
      fi
      SSH_UNAME=$(ssh -q -p "$SSH_VM_PORT" "$USER"@"$IP" uname -s 2>/dev/null || true)
      SSH_UNAME_VERSION=$(ssh -q -p "$SSH_VM_PORT" "$USER"@"$IP" uname -v 2>/dev/null || true)
      OS=$(ssh -q -p "$SSH_VM_PORT" "$USER"@"$IP" hostnamectl 2>/dev/null | grep System || true)
      # Free-BSD
      if [[ ("$SSH_UNAME" == FreeBSD || "$SSH_UNAME_VERSION" =~ FreeBSD) && $FREEBSD_UPDATES == true ]]; then
        echo -e "${OR:-}--- PKG UPDATE ---${CL:-}"
        REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm pkg ssh \
          "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
        RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" pkg update || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        echo -e "\n${OR:-}--- PKG UPGRADE ---${CL:-}"
        RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" pkg upgrade -y || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        echo -e "\n${OR:-}--- PKG CLEANING ---${CL:-}"
        RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" pkg autoremove -y || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        echo
        QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
        return
      elif [[ "$SSH_UNAME" == FreeBSD || "$SSH_UNAME_VERSION" =~ FreeBSD ]]; then
        echo -e "${OR:-} Free BSD skipped by user${CL:-}\n"
        RECORD_UPDATE_RESULT "$VM" skipped 0 || return 1
        return
      # Debian Base
      elif [[ "${OS,,}" =~ debian|ubuntu|mint|kali|neon|devuan ]]; then
        # Check Internet connection
        if ! UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_SSH "$IP" "$SSH_VM_PORT" "$USER"; then
          UPDATE_GUEST_INTERNET_REPORT_FAILURE VM "$VM"
          UPDATE_FAILURE=true
          return
        fi
        if [[ "$USER" != root ]]; then
          UPDATE_USER="sudo "
        fi
        if ! DPKG_REPAIR_PREPARE "vm:$VM" "VM $VM via SSH" DPKG_REPAIR_RUN_SSH "$IP" "$SSH_VM_PORT" "$USER"; then
          ERROR_CODE=1
          ID=$VM
          ERROR_MSG="${DPKG_REPAIR_ERROR:-DPKG_REPAIR_FAILED}"
          ERROR
          return
        fi
        local apt_prefix="$UPDATE_USER"
        if EFFECTIVE_HEADLESS; then
          if [[ -n "$UPDATE_USER" ]]; then
            apt_prefix="${UPDATE_USER}env DEBIAN_FRONTEND=noninteractive "
          else
            apt_prefix="env DEBIAN_FRONTEND=noninteractive "
          fi
        fi
        echo -e "${OR:-}--- APT UPDATE ---${CL:-}"
        RUN_UPDATE_COMMAND ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "timeout $APT_INDEX_REFRESH_TIMEOUT ${apt_prefix}apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT update -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        VM_REFRESH_PENDING_BEFORE || return $?
        echo -e "\n${OR:-}--- APT UPGRADE ---${CL:-}"
        local vm_apt_upgrade
        vm_apt_upgrade=$(VM_APT_UPGRADE_VERB)
        if [[ "$INCLUDE_PHASED_UPDATES" != "true" ]]; then
          RUN_APT_MUTATION "$VM" vm ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" "${apt_prefix}apt-get ${DPKG_OPTIONS_STRING} ${vm_apt_upgrade} -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
          if [[ $ERROR_CODE != "" ]]; then return; fi
        else
          RUN_APT_MUTATION "$VM" vm ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "${apt_prefix}apt-get ${DPKG_OPTIONS_STRING} -o APT::Get::Always-Include-Phased-Updates=true ${vm_apt_upgrade} -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
          if [[ $ERROR_CODE != "" ]]; then return; fi
        fi
        QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
        echo -e "\n${OR:-}--- APT CLEANING ---${CL:-}"
        if RUN_APT_CLEANING_STEP "$VM" vm autoremove \
          ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "${apt_prefix}apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT --purge autoremove -y"; then
          :
        else
          local cleaning_rc=$?
          return "$cleaning_rc"
        fi
        if RUN_APT_CLEANING_STEP "$VM" vm autoclean \
          ssh -q -p "$SSH_VM_PORT" -tt "$USER"@"$IP" "${apt_prefix}apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT autoclean -y"; then
          :
        else
          local cleaning_rc=$?
          return "$cleaning_rc"
        fi
        RUN_GUEST_EXTRA_UPDATES "$VM"
      # Fedora
      elif [[ "$OS" =~ Fedora ]]; then
        echo -e "\n${OR:-}--- DNF UPGRADE ---${CL:-}"
        REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm dnf ssh \
          "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
        RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" dnf -y upgrade || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        echo -e "\n${OR:-}--- DNF CLEANING ---${CL:-}"
        RUN_UPDATE_COMMAND ssh -q -p "$SSH_VM_PORT" "$USER"@"$IP" dnf -y --purge autoremove || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        RUN_GUEST_EXTRA_UPDATES "$VM"
        QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
      # Arch
      elif [[ "$OS" =~ Arch ]]; then
        echo -e "${OR:-}--- PACMAN UPDATE ---${CL:-}"
        # Do not use pacman -Sy alone: that would permit a partial upgrade.
        # Count freshly against the sync database used by the existing -Su path.
        CAPTURE_GUEST_UPDATE_BASELINE "$VM" vm \
          "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
        RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" pacman -Su --noconfirm || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        RUN_GUEST_EXTRA_UPDATES "$VM"
        QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
      # Alpine
      elif [[ "$OS" =~ Alpine ]]; then
        echo -e "${OR:-}--- APK UPDATE ---${CL:-}"
        REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm apk ssh \
          "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
        RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" apk upgrade || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
      # Cent OS
      elif [[ "$OS" =~ CentOS ]]; then
        echo -e "${OR:-}--- YUM UPDATE ---${CL:-}"
        REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm yum ssh \
          "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
        RUN_UPDATE_COMMAND ssh -tt -q -p "$SSH_VM_PORT" "$USER"@"$IP" yum -y update || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$UPDATE_STEP_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
        RUN_GUEST_EXTRA_UPDATES "$VM"
        QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
      # Windows ( WindowsUpdate need admin rights, ...)
#      elif [[ $OS_BASE == "win10" || $OS_BASE == "win11" ]]; then
#        # check updates
#        ssh -p "$SSH_VM_PORT" "$USER@$IP" "powershell.exe -Command Get-WindowsUpdate"
#        # install updates
#        ssh -p "$SSH_VM_PORT" "$USER@$IP" "powershell.exe -Command Install-WindowsUpdate -AcceptAll -IgnoreReboot"
      else
        echo -e "${RD:-}  ❌ The system is not supported.\n  Maybe with later version ;)\n${CL:-}"
        echo -e "  If you want, make a request here: <https://github.com/BassT23/Proxmox/issues>\n"
        RECORD_UPDATE_RESULT "$VM" unsupported 21 || return 1
      fi
      return
    fi
  else
    UPDATE_VM_QEMU
  fi
}

# Reuse the same Windows PowerShell/WUA lifecycle for both transports.  The
# transport is selected before mutation and is not changed if a selected SSH
# command later fails.
UPDATE_VM_SSH_WINDOWS () {
  WINDOWS_UPDATE_TRANSPORT=ssh
  WINDOWS_UPDATE_SSH_HOST="$IP"
  WINDOWS_UPDATE_SSH_PORT="$SSH_VM_PORT"
  WINDOWS_UPDATE_SSH_USER="$USER"
  UPDATE_VM_QEMU_WINDOWS
  local windows_rc=$?
  unset WINDOWS_UPDATE_TRANSPORT WINDOWS_UPDATE_SSH_HOST WINDOWS_UPDATE_SSH_PORT WINDOWS_UPDATE_SSH_USER
  return "$windows_rc"
}

# QEMU
# shellcheck disable=SC2015
UPDATE_VM_QEMU () {
  local qga_ready=false
  if [[ "${GUEST_LIFECYCLE_VM_TRANSPORT:-}" != qga ]]; then
    GUEST_LIFECYCLE_ERROR=qga_mutation_transport_not_preflighted
    GUEST_LIFECYCLE_SET_FAILURE_CLASS transport
    GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
    return 44
  fi
  if ! QGA_CONFIG_ENABLED "$VM"; then
    GUEST_LIFECYCLE_ERROR=qga_mutation_transport_not_configured
    GUEST_LIFECYCLE_SET_FAILURE_CLASS transport
    GUEST_LIFECYCLE_ABORT_UPDATE vm "$VM" "$GUEST_LIFECYCLE_ERROR"
    return 44
  fi
  echo -e " ▶${GN:-} Try to connect via QEMU${CL:-}"
  QGA_ERROR=""
  if WAIT_FOR_QGA; then
    qga_ready=true
    KERNEL=$(qm guest cmd "$VM" get-osinfo | grep kernel-version || true)
    OS=$(qm guest cmd "$VM" get-osinfo | grep name || true)
    if [[ "${OS,,}" =~ windows ]]; then
      UPDATE_VM_QEMU_WINDOWS
      local windows_status=$?
      CVM=""
      return "$windows_status"
    fi
  fi
  if [[ "$qga_ready" == true ]] && CHECK_QGA_EXEC; then
    echo -e "${OR:-}  QEMU Guest Agent is available.${CL:-}\n"
    # Run Update
    if [[ $KERNEL =~ FreeBSD && $FREEBSD_UPDATES == true ]]; then
      echo -e "${OR:-}--- PKG UPDATE ---${CL:-}"
      REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm pkg qga \
        "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
      RUN_QEMU_COMMAND "$VM" -- tcsh -c "pkg update" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      echo -e "\n${OR:-}--- PKG UPGRADE ---${CL:-}"
      RUN_QEMU_COMMAND "$VM" -- tcsh -c "pkg upgrade -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      echo -e "\n${OR:-}--- PKG CLEANING ---${CL:-}"
      RUN_QEMU_COMMAND "$VM" -- tcsh -c "pkg autoremove -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      echo
      QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
      return
    elif [[ "$KERNEL" =~ FreeBSD ]]; then
      echo -e "${OR:-} Free BSD skipped by user${CL:-}\n"
      RECORD_UPDATE_RESULT "$VM" skipped 0 || return 1
      return
    elif [[ ${OS,,} =~ ubuntu|mint|kali|debian|devuan ]]; then
      # Check Internet connection
      if ! UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_QGA "$VM"; then
        UPDATE_GUEST_INTERNET_REPORT_FAILURE VM "$VM"
        UPDATE_FAILURE=true
        return
      fi
      if ! DPKG_REPAIR_PREPARE "vm:$VM" "VM $VM via QEMU Guest Agent" DPKG_REPAIR_RUN_QGA "$VM"; then
        ERROR_CODE=1
        ID=$VM
        ERROR_MSG="${DPKG_REPAIR_ERROR:-DPKG_REPAIR_FAILED}"
        ERROR
        return
      fi
      echo -e "${OR:-}--- APT UPDATE ---${CL:-}"
      RUN_QEMU_COMMAND "$VM" --timeout "$APT_INDEX_REFRESH_TIMEOUT" -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT update -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      VM_REFRESH_PENDING_BEFORE || return $?
      echo -e "\n${OR:-}--- APT UPGRADE ---${CL:-}"
      local vm_apt_upgrade
      vm_apt_upgrade=$(VM_APT_UPGRADE_VERB)
      if [[ "$INCLUDE_PHASED_UPDATES" != "true" ]]; then
        RUN_QEMU_DURABLE "$VM" --timeout 120 -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get $DPKG_OPTIONS_STRING $vm_apt_upgrade -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
      else
        RUN_QEMU_DURABLE "$VM" --timeout 120 -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get $DPKG_OPTIONS_STRING -o APT::Get::Always-Include-Phased-Updates=true $vm_apt_upgrade -y" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
        if [[ $ERROR_CODE != "" ]]; then return; fi
      fi
      QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
      echo -e "\n${OR:-}--- APT CLEANING ---${CL:-}"
      if RUN_APT_CLEANING_STEP "$VM" vm autoremove \
        RUN_QEMU_DURABLE "$VM" --timeout 120 -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT --purge autoremove -y"; then
        :
      else
        local cleaning_rc=$?
        return "$cleaning_rc"
      fi
      if RUN_APT_CLEANING_STEP "$VM" vm autoclean \
        RUN_QEMU_DURABLE "$VM" --timeout 120 -- bash -c "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT autoclean -y"; then
        :
      else
        local cleaning_rc=$?
        return "$cleaning_rc"
      fi
      echo
    elif [[ "$OS" =~ Fedora ]]; then
      echo -e "\n${OR:-}--- DNF UPGRADE ---${CL:-}"
      REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm dnf qga \
        "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
      RUN_QEMU_COMMAND "$VM" -- bash -c "dnf -y upgrade" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      echo -e "\n${OR:-}--- DNF CLEANING ---${CL:-}"
      RUN_QEMU_COMMAND "$VM" -- bash -c "dnf -y --purge autoremove" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      echo
      QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
    elif [[ "$OS" =~ Arch ]]; then
      echo -e "${OR:-}--- PACMAN UPDATE ---${CL:-}"
      # Do not use pacman -Sy alone: that would permit a partial upgrade.
      # Count freshly against the sync database used by the existing -Su path.
      CAPTURE_GUEST_UPDATE_BASELINE "$VM" vm \
        "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
      RUN_QEMU_COMMAND "$VM" -- bash -c "pacman -Su --noconfirm" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      echo
      QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
    elif [[ "$OS" =~ Alpine ]]; then
      echo -e "${OR:-}--- APK UPDATE ---${CL:-}"
      REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm apk qga \
        "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
      RUN_QEMU_COMMAND "$VM" -- ash -c "apk upgrade" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
    elif [[ "$OS" =~ CentOS ]]; then
      echo -e "${OR:-}--- YUM UPDATE ---${CL:-}"
      REFRESH_GUEST_PACKAGE_BASELINE "$VM" vm yum qga \
        "${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}" || return $?
      RUN_QEMU_COMMAND "$VM" -- bash -c "yum -y update" || { ERROR_CODE=$?; ID=$VM; ERROR_MSG="$QEMU_EXEC_OUTPUT"; ERROR; }
      if [[ $ERROR_CODE != "" ]]; then return; fi
      echo
      QUEUE_GUEST_POST_UPDATE_CHECK "$VM"
    elif [[ "${OS,,}" =~ windows ]]; then
      UPDATE_VM_QEMU_WINDOWS
    else
      echo -e "${RD:-}  The system is not supported.\n  Maybe with later version ;)\n${CL:-}"
      echo -e "  If you want, make a request here: <https://github.com/BassT23/Proxmox/issues>\n"
      RECORD_UPDATE_RESULT "$VM" unsupported 21 || return 1
    fi
  else
    echo -e "${RD:-}  ❌ ${QGA_ERROR:-SSH or QEMU guest agent is not initialized on VM $VM}${CL:-}\n\
  ${OR:-}If you want to update VMs, you must set up it by yourself!${CL:-}\n\
  For ssh (harder, but nicer output), check this: <https://github.com/BassT23/Proxmox/blob/${INSTALLED_BRANCH:-master}/ssh.md>\n\
  For QEMU (easy connection), check this: <https://pve.proxmox.com/wiki/Qemu-guest-agent>\n"
    ERROR_CODE=1
    ID=$VM
    ERROR_MSG="${QGA_ERROR:-SSH or QEMU guest agent is not initialized on VM $VM}"
    ERROR
  fi
  CVM=""
}

UPDATE_VM_QEMU_WINDOWS () {
  local encoded result marker update_status processed reboot message preflight_status preflight_reason
  local job_id start_state start_job status_phase status_result status_message status_result_code deadline
  local status_read_retries=0
  local windows_transport="${WINDOWS_UPDATE_TRANSPORT:-qga}"

  if [[ "${WINDOWS_UPDATE_STATUS_ONLY:-false}" != true ]]; then
    GUEST_LIFECYCLE_MUTATION_GUARD "$windows_transport" || return 41
  fi

  WINDOWS_UPDATE_EXEC() {
    local mode="$1" output rc=0
    shift
    if [[ "$windows_transport" != ssh ]]; then
      if [[ "$mode" == readonly ]]; then
        QEMU_GUEST_EXEC_READONLY "$@"
      else
        QEMU_GUEST_EXEC "$@"
      fi
      return
    fi
    shift
    while (($# > 0)) && [[ "$1" != -- ]]; do shift; done
    [[ "${1:-}" == -- ]] && shift
    output=$(UU_SSH_COMMAND_TIMEOUT=30 RUN_SSH_COMMAND \
      "$WINDOWS_UPDATE_SSH_HOST" "$WINDOWS_UPDATE_SSH_PORT" "$WINDOWS_UPDATE_SSH_USER" "$@" 2>&1) || rc=$?
    QEMU_EXEC_STDOUT="$output"
    QEMU_EXEC_STDERR=""
    QEMU_EXEC_OUTPUT="$output"
    QEMU_EXEC_EXITCODE="$rc"
    QEMU_EXEC_TRANSPORT_RC=0
    QEMU_EXEC_ERROR_CLASS=SSH_GUEST_EXEC
    if [[ "$rc" == 124 || "$rc" == 255 ]]; then
      QEMU_EXEC_TRANSPORT_RC=1
      QEMU_EXEC_EXITCODE=0
      [[ "$rc" == 124 ]] && QEMU_EXEC_ERROR_CLASS=SSH_TIMEOUT || QEMU_EXEC_ERROR_CLASS=SSH_CONNECTION_FAILED
    fi
  }

  if ! declare -f WINDOWS_POWERSHELL_ENCODE >/dev/null 2>&1; then
    ERROR_CODE=1
    ID=$VM
    ERROR_MSG="Windows update helper is not installed"
    declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
    ERROR
    return
  fi

  if [[ "${WINDOWS_UPDATE_STATUS_ONLY:-false}" == true ]]; then
    job_id="$UU_WINDOWS_STATUS_ONLY_JOB_ID"
    # Recovery is status-only: reuse the already confirmed guest job and
    # never enter the mutating install-start path.
    start_job="$job_id"
  else
  if ! encoded=$(WINDOWS_POWERSHELL_ENCODE preflight); then
    ERROR_CODE=1
    ID=$VM
    ERROR_MSG="Could not encode the Windows Update preflight command"
    declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
    ERROR
    return
  fi
  WINDOWS_UPDATE_EXEC readonly "$VM" --timeout 30 -- powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$encoded"
  if [[ "$QEMU_EXEC_TRANSPORT_RC" -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
    ERROR_CODE=${QEMU_EXEC_EXITCODE:-1}
    ID=$VM
    ERROR_MSG="${QEMU_EXEC_OUTPUT:-Windows Update preflight failed}"
    declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
    ERROR
    return
  fi
  result=$(printf '%s\n' "$QEMU_EXEC_STDOUT" |
    tr -d '\r' | sed -n '/^UU_WINDOWS|preflight|/p' | tail -n 1)
  IFS='|' read -r marker preflight_status preflight_reason message <<< "$result"
  if [[ "$marker" != UU_WINDOWS || "$preflight_status" != preflight || "$preflight_reason" != ok ]]; then
    ERROR_CODE=1
    ID=$VM
    ERROR_MSG="Windows Update preflight blocked: ${message:-unknown reason}"
    declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
    ERROR
    return
  fi

  job_id="uu-${VM}-$(date -u '+%Y%m%d%H%M%S')-$$-${RANDOM}"
  if ! encoded=$(WINDOWS_POWERSHELL_ENCODE install-start "$job_id"); then
    ERROR_CODE=1
    ID=$VM
    ERROR_MSG="Could not encode the Windows Update PowerShell command"
    declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
    ERROR
    return
  fi

  echo -e "${OR:-}--- WINDOWS UPDATE ---${CL:-}"
  WINDOWS_UPDATE_EXEC mutating "$VM" --timeout 30 -- powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$encoded"
  if [[ "$QEMU_EXEC_TRANSPORT_RC" -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
    ERROR_CODE=${QEMU_EXEC_EXITCODE:-1}
    ID=$VM
    ERROR_MSG="${QEMU_EXEC_OUTPUT:-Windows Update command failed}"
    declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
    ERROR
    return
  fi

  result=$(printf '%s\n' "$QEMU_EXEC_STDOUT" | tr -d '\r' | sed -n '/^UU_WINDOWS|start|/p' | tail -n 1)
  IFS='|' read -r marker update_status start_state start_job message <<< "$result"
  if [[ "$marker" != UU_WINDOWS || "$update_status" != start ||
    ("$start_state" != started && "$start_state" != existing && "$start_state" != existing-active) ||
    ("$start_state" != existing-active && "$start_job" != "$job_id") ||
    ! "$start_job" =~ ^[A-Za-z0-9._-]+$ ]]; then
    ERROR_CODE=1
    ID=$VM
    ERROR_MSG="Invalid Windows Update start response: $result"
    declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
    ERROR
    return
  fi
  fi

  # Only short status reads use the selected transport.  A transport timeout leaves the
  # guest job and its durable state untouched; never issue taskkill or start
  # another mutating command as a reaction to it.
  deadline=$((SECONDS + ${UU_WINDOWS_UPDATE_STATUS_TIMEOUT:-900}))
  while :; do
    if ! encoded=$(WINDOWS_POWERSHELL_ENCODE install-status "$start_job"); then
      ERROR_CODE=1; ID=$VM; ERROR_MSG="Could not encode Windows Update status command"
      declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
      ERROR; return
    fi
    WINDOWS_UPDATE_EXEC readonly "$VM" --timeout 30 -- powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$encoded"
    if [[ "$QEMU_EXEC_TRANSPORT_RC" -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
      if [[ "$windows_transport" == qga && "$QEMU_EXEC_ERROR_CLASS" == QGA_TRANSIENT && "$status_read_retries" -lt 2 ]]; then
        status_read_retries=$((status_read_retries + 1))
        sleep "$status_read_retries"
        continue
      fi
      ERROR_CODE=1; ID=$VM
      ERROR_MSG="Windows Update status is unknown after QGA communication failure: ${QEMU_EXEC_OUTPUT:-unknown}"
      declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
      ERROR; return
    fi
    status_read_retries=0
    result=$(printf '%s\n' "$QEMU_EXEC_STDOUT" | tr -d '\r' | sed -n '/^UU_WINDOWS|status|/p' | tail -n 1)
    IFS='|' read -r marker update_status start_job status_phase processed reboot status_result status_message status_result_code <<< "$result"
    if [[ "$marker" != UU_WINDOWS || "$update_status" != status || "$start_job" != "$job_id" ||
      ! "$processed" =~ ^[0-9]+$ || ("$reboot" != true && "$reboot" != false) ]]; then
      ERROR_CODE=1; ID=$VM; ERROR_MSG="Invalid Windows Update status response: $result"
      declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
      ERROR; return
    fi
    if [[ -n "$status_result_code" && "$status_result_code" != null && ! "$status_result_code" =~ ^-?[0-9]+$ ]]; then
      ERROR_CODE=1; ID=$VM; ERROR_MSG="Invalid Windows Update result code: $result"
      declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
      ERROR; return
    fi
    if [[ "$status_phase" == completed ]]; then
      if [[ "$status_result" != ok ]]; then
        ERROR_CODE=1; ID=$VM; ERROR_MSG="Windows Update failed: ${status_message:-unknown}"
        declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" "$status_result_code" "$reboot" "$processed" || true
        ERROR; return
      fi
      echo "Windows updates processed: $processed"
      declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" success 0 "$status_result_code" "$reboot" "$processed" || true
      [[ "$reboot" == true ]] && echo -e "${OR:-}Reboot required; no automatic reboot was performed.${CL:-}"
      return
    fi
    if [[ "$status_phase" == failed || "$status_phase" == unknown ]]; then
      ERROR_CODE=1; ID=$VM; ERROR_MSG="Windows Update state is ${status_phase}: ${status_message:-unknown}"
      declare -f STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1 && STATUS_MODEL_UPDATE_RESULT "$VM" failed "$ERROR_CODE" || true
      ERROR; return
    fi
    if [[ "$deadline" -gt 0 && "$SECONDS" -ge "$deadline" ]]; then
      # The controller deadline is not a guest-job deadline. Preserve the
      # guest job identity for a later read-only recovery and let job-runner
      # publish an unresolved state instead of a false installation failure.
      local unresolved_dir unresolved_file
      unresolved_dir="${UU_TEMP_STATE_DIR:-${UU_REMOTE_WORK_DIR:-${LOCAL_FILES:-/etc/ultimate-updater}/temp}}"
      unresolved_file="$unresolved_dir/windows-update-unresolved"
      mkdir -p -- "$unresolved_dir" 2>/dev/null || true
      {
        printf 'job_id=%s\n' "$job_id"
        printf 'target=%s\n' "$VM"
        printf 'reason=controller-timeout\n'
        printf 'recorded_at=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      } > "${unresolved_file}.tmp.$$" 2>/dev/null &&
        mv -f -- "${unresolved_file}.tmp.$$" "$unresolved_file" 2>/dev/null || true
      WINDOWS_UPDATE_UNRESOLVED=true
      ERROR_CODE=75; ID=$VM; ERROR_MSG="Windows Update controller timeout; guest job $job_id remains unresolved"
      ERROR; return "$ERROR_CODE"
    fi
    sleep 2
  done
}

## General ##
if ! READ_CONFIG; then
  exit 1
fi
if ! INITIALIZE_JOB_RUNTIME_PATHS; then
  printf 'Could not initialize an isolated updater runtime directory.\n' >&2
  exit 1
fi

# Debug
DEBUG=$(awk -F'"' '/^DEBUG=/ {print $2}' $CONFIG_FILE)
if [[ "$DEBUG" == true ]]; then
  set -x
fi

# Logging
LOG_TEE_PID=""
OUTPUT_TO_FILE () {
  echo 'EXEC_HOST="'"$HOSTNAME"'"' > "$TEMP_STATE_DIR/exec_host"
  if [[ "$RICM" != true ]]; then
    touch "$LOG_FILE"
    exec 3>&1 4>&2
    exec > >(tee "$LOG_FILE") 2>&1
    LOG_TEE_PID=$!
  fi
  # Welcome-Screen
  if [[ -f "/etc/update-motd.d/01-welcome-screen" && -x "/etc/update-motd.d/01-welcome-screen" ]]; then
    WELCOME_SCREEN=true
    if [[ "$RICM" != true ]]; then
      touch "$CHECK_OUTPUT_FILE"
    fi
  fi
}
# shellcheck disable=SC2329
STOP_LOGGING () {
  local tee_pid="${LOG_TEE_PID:-}"
  [[ -n "$tee_pid" ]] || return 0
  exec 1>&3 2>&4
  exec 3>&- 4>&-
  wait "$tee_pid" 2>/dev/null || true
  LOG_TEE_PID=""
}

# shellcheck disable=SC2329
CLEAN_LOGFILE () {
  if [[ "$RICM" != true ]]; then
    local raw_file clean_file log_uid log_gid log_mode clean_uid clean_gid
    STOP_LOGGING
    [[ -f "$LOG_FILE" ]] || return 0
    raw_file=$(mktemp -- "${LOG_FILE}.raw.XXXXXX") || return 0
    clean_file=$(mktemp -- "${LOG_FILE}.clean.XXXXXX") || {
      rm -f -- "$raw_file"
      return 0
    }
    if ! tail -n +2 -- "$LOG_FILE" > "$raw_file"; then
      rm -f -- "$raw_file" "$clean_file"
      return 0
    fi
    if ! sed -r "s/\x1B\[([0-9]{1,3}(;[0-9]{1,3})*)?[mGK]//g" \
      "$raw_file" > "$clean_file"; then
      rm -f -- "$raw_file" "$clean_file"
      return 0
    fi
    if ! IFS=' ' read -r log_uid log_gid log_mode < <(stat -c '%u %g %a' -- "$LOG_FILE") ||
      ! IFS=' ' read -r clean_uid clean_gid < <(stat -c '%u %g' -- "$clean_file"); then
      rm -f -- "$raw_file" "$clean_file"
      return 0
    fi
    if [[ "$clean_uid:$clean_gid" != "$log_uid:$log_gid" ]] &&
      ! chown "$log_uid:$log_gid" "$clean_file"; then
      rm -f -- "$raw_file" "$clean_file"
      return 0
    fi
    if ! chmod "$log_mode" "$clean_file" || ! mv -f -- "$clean_file" "$LOG_FILE"; then
      rm -f -- "$raw_file" "$clean_file"
      return 0
    fi
    rm -f -- "$raw_file"
  fi
}

# Error handling
ERROR () {
  local lifecycle_error_code
  UPDATE_FAILURE=true
  if [[ "${WINDOWS_UPDATE_UNRESOLVED:-false}" != true &&
    "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" == "${ID:-}" &&
    "${GUEST_LIFECYCLE_ERROR:-}" != "" ]] &&
    declare -F STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
    case "${GUEST_LIFECYCLE_FAILURE_CODE:-}" in
      LIFECYCLE_UNSAFE_STATE|LIFECYCLE_STATE_UNVERIFIED|\
      LIFECYCLE_TRANSPORT_UNAVAILABLE|LIFECYCLE_TASK_GUARD_BLOCKED)
        lifecycle_error_code="$GUEST_LIFECYCLE_FAILURE_CODE"
        ;;
      *) lifecycle_error_code=LIFECYCLE_STATE_UNVERIFIED ;;
    esac
    STATUS_MODEL_UPDATE_RESULT "$ID" failed "${ERROR_CODE:-1}" "" "" "" "" \
      "$lifecycle_error_code" "$ERROR_MSG" || true
  elif [[ "${WINDOWS_UPDATE_UNRESOLVED:-false}" != true &&
    "${CCONTAINER:-}" == true && "${ID:-}" =~ ^[0-9]+$ ]] &&
    declare -F STATUS_MODEL_UPDATE_RESULT >/dev/null 2>&1; then
    STATUS_MODEL_UPDATE_RESULT "$ID" failed "${ERROR_CODE:-1}" || true
  fi
  echo -e "$ID : $NAME" | tee -a "$ERROR_LOG_FILE" >/dev/null 2>&1
  echo -e "Error code:   $ERROR_CODE" | tee -a "$ERROR_LOG_FILE" >/dev/null 2>&1
  echo -e "Error output: $ERROR_MSG\n" | tee -a "$ERROR_LOG_FILE" >/dev/null 2>&1
  echo
}

UPDATE_FINAL_RC() {
  local command_rc="${1:-0}"
  local warning_rc="${UPDATE_WARNING_RC:-10}"
  local marker_dir marker_temp
  if [[ "$command_rc" -ne 0 || "$UPDATE_FAILURE" == true || "$SAFETY_FAILURE" == true ]]; then
    return 1
  fi
  if [[ "${REMOTE_TARGET_DISPATCHED:-false}" != true &&
    "${UPDATE_RESULT_RECORDED:-false}" != true ]]; then
    if [[ "${UPDATE_SELECTION_NOOP:-false}" == true &&
      "${USE_INTERNAL_TARGET_SELECTION:-false}" == true ]]; then
      if [[ "${UU_JOB_RUNTIME_MANAGED:-false}" == true ]]; then
        marker_dir="${UU_JOB_WORK_DIR:-}"
        [[ -n "$marker_dir" && -d "$marker_dir" && ! -L "$marker_dir" ]] || {
          printf 'Could not record the verified empty cluster selection.\n' >&2
          return 1
        }
        marker_temp=$(mktemp -- "$marker_dir/.cluster-selection-noop.XXXXXX") || return 1
        if ! printf 'schema_version=1\nreason=no-selected-targets\n' > "$marker_temp" ||
          ! chmod 0600 "$marker_temp" ||
          ! mv -f -- "$marker_temp" "$marker_dir/cluster-selection-noop"; then
          rm -f -- "$marker_temp"
          printf 'Could not record the verified empty cluster selection.\n' >&2
          return 1
        fi
      fi
      # Match the established neutral/no-op exit contract. A managed job
      # runner accepts this only with the run-scoped marker above; it must not
      # infer a skip from a missing target result.
      return "$warning_rc"
    fi
    # A missing result is not a neutral no-op.  Returning exit 10 here lets a
    # remote job runner mistake an incomplete handoff for skipped work.  Keep
    # the result fail-closed unless an explicit target result was recorded.
    UPDATE_FAILURE=true
    printf 'Update result was not recorded; refusing to classify the run as a no-op.\n' >&2
    return 1
  fi
  if [[ "${UPDATE_WARNING:-false}" == true ]]; then
    return "$warning_rc"
  fi
  return 0
}

ERROR_LOGGING () {
  touch "$ERROR_LOG_FILE"
  true > "$ERROR_LOG_FILE"
}

# shellcheck disable=SC2329
UPDATE_MAIL_BODY() {
  if [[ "${SINGLE_UPDATE:-false}" != true && -f "$LOCAL_FILES/status.json" ]] &&
    declare -f STATUS_MODEL_RENDER_NOTIFICATION >/dev/null 2>&1; then
    local status_notification status_body
    if status_notification=$(STATUS_MODEL_RENDER_NOTIFICATION "$LOCAL_FILES/status.json" update "" "" "$UPDATE_RUN_STARTED_AT" 2>/dev/null) &&
      [[ "$status_notification" == STATE=* ]]; then
      status_body=${status_notification#*$'\n'}
      printf '%s\n' "$status_body"
      return 0
    fi
  fi
  local warning_rc="${UPDATE_WARNING_RC:-10}"
  local target="${ID:-${CONTAINER:-${VM:-$HOSTNAME}}}"
  local display_name="${NAME:-$target}" target_type="host" icon="🐧" package_count
  if [[ "${CVM:-}" == true || "${VM:-}" =~ ^[0-9]+$ ]]; then
    target_type="vm"
  elif [[ "${CCONTAINER:-}" == true || "${CONTAINER:-}" =~ ^[0-9]+$ || "${ID:-}" =~ ^[0-9]+$ ]]; then
    target_type="lxc"
  fi
  package_count=$(grep -Eo '[0-9]+ (upgraded|updated|processed)' "$LOG_FILE" 2>/dev/null | tail -n 1 || true)
  printf 'Ultimate Updater update summary\n\n'
  printf '🖥️ %s\n\n' "$HOSTNAME"
  if [[ "$target_type" != host && ! ( "$target" == "$HOSTNAME" && "$display_name" == "$HOSTNAME" ) ]]; then
    [[ "$display_name" == "$target" ]] && display_name=""
    if [[ -n "$display_name" ]]; then
      printf '%s %s · %s\n' "$icon" "$target" "$display_name"
    else
      printf '%s %s\n' "$icon" "$target"
    fi
  fi
  if [[ "${EXIT_CODE:-1}" -eq 0 && ! -s "$ERROR_LOG_FILE" ]]; then
    printf '✅ Update successful\n'
    [[ -n "$package_count" ]] && printf '⬆️ %s\n' "$package_count"
  elif [[ "${EXIT_CODE:-1}" -eq "$warning_rc" && ! -s "$ERROR_LOG_FILE" ]]; then
    if [[ "${UPDATE_WARNING_REAL:-false}" == true ]]; then
      printf '⚠️ Update completed with warnings\n'
      printf 'One or more selected targets completed with warnings; see the run log for details.\n'
    elif [[ "${SINGLE_UPDATE:-false}" == true && "${UPDATE_RESULT_RECORDED:-false}" == true &&
      "${UPDATE_PENDING_BEFORE[${UPDATE_RESULT_TARGET:-}]-}" == 0 ]]; then
      printf '✅ Up to date; no package mutation was required.\n'
    else
      printf '⏭️ Update skipped; no package mutation was required.\n'
    fi
  else
    printf '⚠️ Update failed\n'
    printf 'Exitcode: %s\n' "${EXIT_CODE:-1}"
    [[ -s "$ERROR_LOG_FILE" ]] && sed -n '1,4p' "$ERROR_LOG_FILE"
  fi
  if grep -Eqi 'reboot required|reboot needed' "$LOG_FILE" 2>/dev/null; then
    printf '🔄 Reboot required\n'
  fi
}

if [[ $EXIT_ON_ERROR == false ]]; then
  ERROR_LOGGING
else
  set -e
fi

# Exit
# shellcheck disable=SC2329
GUEST_LIFECYCLE_FINALIZE_ON_EXIT() {
  local kind target
  [[ "${WILL_STOP:-false}" == true ]] || return 0
  if [[ "${CCONTAINER:-false}" == true && "${CONTAINER:-}" =~ ^[0-9]+$ ]]; then
    kind=lxc; target="$CONTAINER"
  elif [[ "${CVM:-false}" == true && "${VM:-}" =~ ^[0-9]+$ ]]; then
    kind=vm; target="$VM"
  else
    GUEST_LIFECYCLE_ERROR=exit_target_identity_missing
    return 1
  fi
  [[ "${GUEST_LIFECYCLE_STARTED_BY_JOB:-false}" == true &&
    "${GUEST_LIFECYCLE_ORIGINAL_STATE:-}" == stopped &&
    "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" != "$target" ]] || {
      GUEST_LIFECYCLE_ERROR=exit_restore_not_proven_safe
      GUEST_LIFECYCLE_ABORT_UPDATE "$kind" "$target" "$GUEST_LIFECYCLE_ERROR" || true
      return 1
    }
  if ! GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$kind" "$target" exit_finalization ||
    ! GUEST_LIFECYCLE_MAY_RESTORE_STOPPED "$kind" "$target"; then
    GUEST_LIFECYCLE_ABORT_UPDATE "$kind" "$target" "${GUEST_LIFECYCLE_ERROR:-exit_lifecycle_unverified}" || true
    return 1
  fi
  case "$kind" in
    lxc) RESTORE_STOPPED_LXC "$target" || { GUEST_LIFECYCLE_ERROR=exit_lxc_restore_failed; GUEST_LIFECYCLE_ABORT_UPDATE "$kind" "$target" "$GUEST_LIFECYCLE_ERROR" || true; return 1; } ;;
    vm) RESTORE_STOPPED_VM "$target" || { GUEST_LIFECYCLE_ERROR=exit_vm_restore_failed; GUEST_LIFECYCLE_ABORT_UPDATE "$kind" "$target" "$GUEST_LIFECYCLE_ERROR" || true; return 1; } ;;
  esac
  WILL_STOP=false
  START_WAITING=false
  return 0
}

EXIT () {
  EXIT_CODE=$?
  local warning_rc="${UPDATE_WARNING_RC:-10}" remote_output_temp remote_output_move
  declare -F PROXMOX_TASK_CLEANUP_TEMP_FILES >/dev/null 2>&1 && PROXMOX_TASK_CLEANUP_TEMP_FILES
  if [[ "${WILL_STOP:-false}" == true ]] && ! GUEST_LIFECYCLE_FINALIZE_ON_EXIT; then
    EXIT_CODE=1
  fi
  if declare -f CLEAR_PACKAGE_MUTATION_RESERVATIONS >/dev/null 2>&1; then
    CLEAR_PACKAGE_MUTATION_RESERVATIONS
  fi
  if [[ -f "$TEMP_STATE_DIR/exec_host" ]]; then
    EXEC_HOST=$(awk -F'"' '/^EXEC_HOST=/ {print $2}' "$TEMP_STATE_DIR/exec_host")
  fi
  # Avoid copying check-output back to the same host. Remote cluster
  # updates are collected by the initiating node after the remote run.
  if [[ "$WELCOME_SCREEN" == true && -n "$EXEC_HOST" && "$HOSTNAME" != "$EXEC_HOST" &&
    "${UU_REMOTE_NODE_HANDOFF:-false}" != true ]]; then
    remote_output_temp="$LOCAL_FILES/.check-output.$$.${RANDOM}"
    printf -v remote_output_move 'mv -f -- %q %q' "$remote_output_temp" "$LOCAL_FILES/check-output"
    if scp "$CHECK_OUTPUT_FILE" "$EXEC_HOST:$remote_output_temp"; then
      ssh -q "$EXEC_HOST" "$remote_output_move" || true
    fi
  fi
  if [[ "${INITIAL_INVENTORY_CLI:-false}" == true ]]; then
    rm -f -- "${TEMP_STATE_DIR:?}/var"
    FINALIZE_JOB_RUNTIME || true
    exit "$EXIT_CODE"
  fi
  # Check-only runs own their notification and final status handling.
  if [[ "${CHECK_ONLY_RUN:-false}" == true ]]; then
    :
  # Help/version and other informational commands use the shared EXIT trap
  # only for cleanup; they are not update runs and must not mark a target or
  # emit update completion/error handling.
  elif [[ "${NON_UPDATE_COMMAND:-false}" == true ]]; then
    :
  # Exit without echo
  elif [[ "$EXIT_CODE" == 2 ]]; then
    FINALIZE_JOB_RUNTIME || true
    exit
  # Update Finish
  elif [[ "$EXIT_CODE" == "$warning_rc" ]]; then
    if [[ "${SELF_UPDATE_RUN:-false}" != true &&
      "${UU_DEFER_UPDATE_MAIL:-false}" != true ]] &&
      declare -f STATUS_MODEL_SEND_APPRISE_UPDATE_NOTIFICATION >/dev/null 2>&1; then
      STATUS_MODEL_SEND_APPRISE_UPDATE_NOTIFICATION "$LOCAL_FILES/status.json" \
        "${UPDATE_RUN_STARTED_AT:-}" || true
    fi
    if [[ "${UPDATE_WARNING_REAL:-false}" == true && "$RICM" != true ]]; then
      echo -e "${OR:-}⚠ Finished with warnings; no confirmed package mutation was recorded.${CL:-}\n"
      CLEAN_LOGFILE
    elif [[ "${SINGLE_UPDATE:-false}" == true && "${UPDATE_RESULT_RECORDED:-false}" == true &&
      "${UPDATE_PENDING_BEFORE[${UPDATE_RESULT_TARGET:-}]-}" == 0 && "$RICM" != true ]]; then
      echo -e "${GN:-}✅ Up to date; no package mutation was required.${CL:-}\n"
    elif [[ "$RICM" != true ]]; then
      echo -e "${OR:-}⏭ Update skipped; no package mutation was required.${CL:-}\n"
    fi
  elif [[ "$EXIT_CODE" == 0 ]]; then
    if [[ "${SELF_UPDATE_RUN:-false}" != true &&
      "${UU_DEFER_UPDATE_MAIL:-false}" != true ]] &&
      declare -f STATUS_MODEL_SEND_APPRISE_UPDATE_NOTIFICATION >/dev/null 2>&1; then
      STATUS_MODEL_SEND_APPRISE_UPDATE_NOTIFICATION "$LOCAL_FILES/status.json" \
        "${UPDATE_RUN_STARTED_AT:-}" || true
    fi
    if [[ "$RICM" != true ]]; then
      if [[ -f $ERROR_LOG_FILE && -s $ERROR_LOG_FILE ]]; then
        echo -e "${OR:-}❌ Finished, with errors.${CL:-}\n"
        echo -e "Please checkout ${RUNTIME_CANON_ERROR_LOG_FILE:-$ERROR_LOG_FILE}"
        echo
        CLEAN_LOGFILE
        if [[ "${NON_UPDATE_COMMAND:-false}" != true && "${SELF_UPDATE_RUN:-false}" != true && "${UU_DEFER_UPDATE_MAIL:-false}" != true ]]; then
          if declare -f STATUS_MODEL_SEND_HTML_MAIL >/dev/null 2>&1; then
            UPDATE_MAIL_BODY |
              STATUS_MODEL_SEND_HTML_MAIL "Ultimate Updater summary - $HOSTNAME" "$EMAIL_SENDER" "$EMAIL_USER" 2>/dev/null || true
          elif declare -f STATUS_MODEL_SEND_TEXT_MAIL >/dev/null 2>&1; then
            UPDATE_MAIL_BODY |
              STATUS_MODEL_SEND_TEXT_MAIL "Ultimate Updater summary - $HOSTNAME" "$EMAIL_SENDER" "$EMAIL_USER" 2>/dev/null || true
          else
            UPDATE_MAIL_BODY |
              sed -r -e "s/\x1B\[[0-?]*[ -/]*[@-~]//g" -e "s/\x1B\][^\x07]*(\x07|\x1B\\\\)//g" \
              -e "s/\[[0-9]{1,3}(;[0-9]{1,3})*m//g" |
              mail -a 'Content-Type: text/plain; charset=UTF-8' -a 'Content-Transfer-Encoding: 8bit' -r "$EMAIL_SENDER" -s "Ultimate Updater summary - $HOSTNAME" "$EMAIL_USER" 2>/dev/null || true
          fi
        fi
      else
        echo -e "${GN:-}✅ Finished.${CL:-}\n"
        "$LOCAL_FILES/exit/passed.sh"
        CLEAN_LOGFILE
        if [[ "$EMAIL_ONLY_ERROR" != true ]]; then
          if [[ "${NON_UPDATE_COMMAND:-false}" != true && "${SELF_UPDATE_RUN:-false}" != true && "${UU_DEFER_UPDATE_MAIL:-false}" != true ]]; then
            if declare -f STATUS_MODEL_SEND_HTML_MAIL >/dev/null 2>&1; then
              UPDATE_MAIL_BODY |
                STATUS_MODEL_SEND_HTML_MAIL "Ultimate Updater" "$EMAIL_SENDER" "$EMAIL_USER" 2>/dev/null || true
            elif declare -f STATUS_MODEL_SEND_TEXT_MAIL >/dev/null 2>&1; then
              UPDATE_MAIL_BODY |
                STATUS_MODEL_SEND_TEXT_MAIL "Ultimate Updater" "$EMAIL_SENDER" "$EMAIL_USER" 2>/dev/null || true
            else
              UPDATE_MAIL_BODY |
                sed -r -e "s/\x1B\[[0-?]*[ -/]*[@-~]//g" -e "s/\x1B\][^\x07]*(\x07|\x1B\\\\)//g" \
              -e "s/\[[0-9]{1,3}(;[0-9]{1,3})*m//g" |
                mail -a 'Content-Type: text/plain; charset=UTF-8' -a 'Content-Transfer-Encoding: 8bit' -r "$EMAIL_SENDER" -s "Ultimate Updater" "$EMAIL_USER" 2>/dev/null || true
            fi
          fi
        fi
      fi
    fi
  else
  # Update Error
    if [[ "${SELF_UPDATE_RUN:-false}" != true &&
      "${UU_DEFER_UPDATE_MAIL:-false}" != true ]] &&
      declare -f STATUS_MODEL_SEND_APPRISE_UPDATE_NOTIFICATION >/dev/null 2>&1; then
      STATUS_MODEL_SEND_APPRISE_UPDATE_NOTIFICATION "$LOCAL_FILES/status.json" \
        "${UPDATE_RUN_STARTED_AT:-}" || true
    fi
    if [[ "$RICM" != true ]]; then
      echo -e "${RD:-}⚠  Error during update --- Exit Code: $EXIT_CODE${CL:-}\n"
      "$LOCAL_FILES/exit/error.sh"
      CLEAN_LOGFILE
      if [[ "${NON_UPDATE_COMMAND:-false}" != true && "${SELF_UPDATE_RUN:-false}" != true && "${UU_DEFER_UPDATE_MAIL:-false}" != true ]]; then
        if declare -f STATUS_MODEL_SEND_HTML_MAIL >/dev/null 2>&1; then
          UPDATE_MAIL_BODY |
            STATUS_MODEL_SEND_HTML_MAIL "Ultimate Updater summary - $HOSTNAME" "$EMAIL_SENDER" "$EMAIL_USER" 2>/dev/null
        elif declare -f STATUS_MODEL_SEND_TEXT_MAIL >/dev/null 2>&1; then
          UPDATE_MAIL_BODY |
            STATUS_MODEL_SEND_TEXT_MAIL "Ultimate Updater summary - $HOSTNAME" "$EMAIL_SENDER" "$EMAIL_USER" 2>/dev/null
        else
          UPDATE_MAIL_BODY |
            sed -r -e "s/\x1B\[[0-?]*[ -/]*[@-~]//g" -e "s/\x1B\][^\x07]*(\x07|\x1B\\\\)//g" \
              -e "s/\[[0-9]{1,3}(;[0-9]{1,3})*m//g" |
            mail -a 'Content-Type: text/plain; charset=UTF-8' -a 'Content-Transfer-Encoding: 8bit' -r "$EMAIL_SENDER" -s "Ultimate Updater summary - $HOSTNAME" "$EMAIL_USER" 2>/dev/null
        fi
      fi
    fi
  fi
  sleep 3
  rm -f -- "${TEMP_STATE_DIR:?}/var"
  FINALIZE_JOB_RUNTIME || true
  exit "$EXIT_CODE"
}
trap EXIT EXIT

# Check Cluster Mode
if [[ -f "/etc/corosync/corosync.conf" ]]; then
  HOSTS=$(awk '/ring0_addr/{print $2}' "/etc/corosync/corosync.conf")
  MODE="Cluster "
else
  MODE="  Host  "
fi

# Run
export TERM=xterm-256color
OUTPUT_TO_FILE
IP=$(hostname -i | cut -d ' ' -f1)
ARGUMENTS "$@"
ARGUMENT_RESULT=$?
if [[ "$ARGUMENT_RESULT" -ne 0 ]]; then
  exit "$ARGUMENT_RESULT"
fi
if [[ "$REMOTE_TARGET_DISPATCHED" == true ]]; then
  exit 0
fi

# Recovery is deliberately a separate, read-only guest-state path.  It is
# used only by job-runner for an already-started Windows job and must never
# enter the normal target loop, backup flow, or install-start path.
if [[ -n "${UU_WINDOWS_STATUS_ONLY_JOB_ID:-}" ]]; then
  if [[ ! "${UU_WINDOWS_STATUS_ONLY_JOB_ID}" =~ ^[A-Za-z0-9._-]+$ ||
    ! "${UU_WINDOWS_STATUS_ONLY_VM:-}" =~ ^[0-9]+$ ]]; then
    printf 'Invalid Windows recovery identity.\n' >&2
    exit 2
  fi
  VM="$UU_WINDOWS_STATUS_ONLY_VM"
  NAME="Windows VM $VM"
  OS="Windows"
  CVM=true
  WINDOWS_UPDATE_STATUS_ONLY=true
  UPDATE_VM_QEMU_WINDOWS
  exit $?
fi

# Run without commands (Automatic Mode)
if [[ "$COMMAND" != true ]]; then
  TAG_LOG=true
  HEADER_INFO
  if [[ $EXIT_ON_ERROR == false ]]; then echo -e "ℹ ${OR:-} Continue after errors: enabled${CL:-}\n"; else echo -e "ℹ ${OR:-} Continue after errors: disabled${CL:-}\n"; fi
  if [[ "$MODE" =~ Cluster ]]; then
    HOST_UPDATE_START
  else
    echo -e "🔄${GN:-} Updating Host${CL:-} : ${GN:-}$IP | ($HOSTNAME)${CL:-}\n"
    if [[ "$WITH_HOST" == true ]] && { [[ "${UU_UPDATE_SCOPE:-}" == host || "$USE_INTERNAL_TARGET_SELECTION" != true ]] || TARGET_SELECTION_ALLOWS update "host:$(hostname -s 2>/dev/null || hostname)" "host:$(hostname -s 2>/dev/null || hostname)"; }; then
      UPDATE_HOST_ITSELF
    else
      echo -e "⏩${BL:-} Skipped host itself by the user${CL:-}\n\n"
    fi
    if [[ "$WITH_LXC" == true ]]; then
      CONTAINER_UPDATE_START
    else
      echo -e "⏩${BL:-} Skipped all containers by the user${CL:-}\n"
    fi
    if [[ "$WITH_VM" == true ]]; then
      VM_UPDATE_START
    else
      echo -e "⏩${BL:-} Skipped all VMs by the user${CL:-}\n"
    fi
  fi
fi

if [[ "$SAFETY_FAILURE" == true ]]; then
  exit 1
fi

if [[ "$SINGLE_UPDATE" == true && "$SINGLE_TARGET_EXECUTED" != true ]]; then
  printf 'Explicit target %s was not updated; no update lifecycle was started.\n' "$ONLY" >&2
  UPDATE_FAILURE=true
fi

final_rc=0
UPDATE_FINAL_RC 0 || final_rc=$?
if [[ "$final_rc" -eq 1 ]]; then
  exit 1
fi
exit "$final_rc"
