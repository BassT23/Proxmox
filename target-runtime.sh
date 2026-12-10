#!/bin/bash

# Small shared runtime helpers for the Target -> Transport -> Updater split.
# These wrappers only select an existing transport; they do not add retries,
# lifecycle handling, authentication, or update policy.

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

REFRESH_APT_PACKAGE_LISTS() {
  local refresh_output refresh_rc
  refresh_output=$(RUN_LOCAL_COMMAND timeout "${UU_CHECK_APT_UPDATE_TIMEOUT:-120}" \
    env DEBIAN_FRONTEND=noninteractive apt-get update -y 2>&1)
  refresh_rc=$?
  if [[ "$refresh_rc" -ne 0 ]]; then
    SECURITY_APT_UPDATES=null
    NORMAL_APT_UPDATES=null
    APT_COUNTS_TOTAL=null
    [[ "${DEBUG:-false}" == true && -n "$refresh_output" ]] &&
      printf '%s\n' "$refresh_output"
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
    refresh_command='if [ "$(id -u)" -eq 0 ]; then if refresh_output=$(DEBIAN_FRONTEND=noninteractive apt-get update -y 2>&1); then refresh_rc=0; else refresh_rc=$?; fi; elif command -v sudo >/dev/null 2>&1; then if refresh_output=$(sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update -y 2>&1); then refresh_rc=0; else refresh_rc=$?; fi; else refresh_rc=126; refresh_output="non-root check requires non-interactive sudo for apt-get update"; fi; if [ "$refresh_rc" -ne 0 ]; then printf "UU_PACKAGE_CHECK_FAILURE phase=apt-index-refresh rc=%s\\n%s\\n" "$refresh_rc" "$refresh_output" >&2; exit "$refresh_rc"; fi'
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

RUN_PROXMOX_COMMAND() {
  if [[ "${DEBUG:-false}" == true ]]; then
    "$@"
    return $?
  fi
  local command_rc
  "$@" 2>&1 | PROXMOX_FILTER_TASK_OUTPUT
  command_rc=${PIPESTATUS[0]}
  return "$command_rc"
}

RUN_PROXMOX_CAPTURE() {
  local rc
  PROXMOX_CAPTURE_OUTPUT=$("$@" 2>&1)
  rc=$?
  if [[ "${DEBUG:-false}" == true && -n "$PROXMOX_CAPTURE_OUTPUT" ]]; then
    printf '%s\n' "$PROXMOX_CAPTURE_OUTPUT"
  fi
  return "$rc"
}
