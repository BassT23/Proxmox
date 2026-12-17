#!/bin/bash

# External Linux target support over SSH.
# This historically named file owns SSH discovery and ordinary apt/dnf actions.

set -o pipefail

LOCAL_FILES="${UU_LOCAL_FILES:-/etc/ultimate-updater}"
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
INVENTORY_SCRIPT="${TARGET_INVENTORY_SCRIPT:-$LOCAL_FILES/target-inventory.sh}"
STATUS_MODEL_SCRIPT="${STATUS_MODEL_SCRIPT:-$LOCAL_FILES/status-model.sh}"
INVENTORY_FILE="${TARGET_INVENTORY_FILE:-$LOCAL_FILES/targets.conf}"
RUNTIME_SCRIPT="${TARGET_RUNTIME_SCRIPT:-$LOCAL_FILES/target-runtime.sh}"
EXTERNAL_HELPER_PATH="${EXTERNAL_HELPER_PATH:-/usr/local/sbin/ultimate-updater-external}"
EXTERNAL_HELPER_VERSION="1"
EXTERNAL_SAFETY_SCRIPT="${EXTERNAL_SAFETY_SCRIPT:-$LOCAL_FILES/external-backup-safety.sh}"
UU_EFFECTIVE_HEADLESS=$(awk -F'"' '/^IN_HEADLESS_MODE=/ {print $2; exit}' "$LOCAL_FILES/update.conf" 2>/dev/null || true)
if [[ "${UU_NONINTERACTIVE:-false}" == true || "$UU_EFFECTIVE_HEADLESS" == true ]]; then
  UU_EFFECTIVE_HEADLESS=true
else
  UU_EFFECTIVE_HEADLESS=false
fi
[[ -f "$INVENTORY_SCRIPT" ]] || INVENTORY_SCRIPT="$SCRIPT_DIR/target-inventory.sh"
[[ -f "$STATUS_MODEL_SCRIPT" ]] || STATUS_MODEL_SCRIPT="$SCRIPT_DIR/status-model.sh"
[[ -f "$RUNTIME_SCRIPT" ]] || RUNTIME_SCRIPT="$SCRIPT_DIR/target-runtime.sh"
# shellcheck disable=SC1090
source "$INVENTORY_SCRIPT"
# shellcheck disable=SC1090
source "$STATUS_MODEL_SCRIPT"
TARGET_INVENTORY_FILE="$INVENTORY_FILE"
# shellcheck disable=SC1090
if [[ -f "$RUNTIME_SCRIPT" ]]; then
  source "$RUNTIME_SCRIPT"
else
  RUN_SSH_COMMAND() {
    local host="$1" port="$2" user="$3"
    shift 3
    ssh -q -o BatchMode=yes -o ConnectTimeout=5 -p "$port" "$user@$host" "$@"
  }
  CLASSIFY_SSH_EXIT() {
    case "$1" in
      0) printf 'SSH_OK' ;;
      124) printf 'SSH_TIMEOUT' ;;
      255) printf 'SSH_CONNECTION_FAILED' ;;
      *) printf 'REMOTE_COMMAND_FAILED' ;;
    esac
  }
fi

usage() { printf 'Usage: %s check TARGET | TARGET\n' "$0"; }

load_target() {
  local target="$1"
  TARGET_INVENTORY_VALIDATE "${TARGET_INVENTORY_FILE:-$LOCAL_FILES/targets.conf}" || {
    printf 'external-linux: invalid target inventory: %s\n' "$TARGET_INVENTORY_ERROR" >&2
    return 2
  }
  [[ -n "${TARGET_TRANSPORT[$target]:-}" ]] || {
    printf 'external-linux: target not found: %s\n' "$target" >&2
    return 3
  }
  [[ "${TARGET_TRANSPORT[$target]}" == ssh ]] || {
    printf 'external-linux: target %s does not use SSH\n' "$target" >&2
    return 2
  }
  EXTERNAL_TARGET="$target"
  EXTERNAL_HOST="${TARGET_HOST[$target]}"
  EXTERNAL_PORT="${TARGET_PORT[$target]:-22}"
  EXTERNAL_USER="${TARGET_USER[$target]:-root}"
  EXTERNAL_IDENTITY_FILE="${TARGET_IDENTITY_FILE[$target]:-}"
  if [[ -n "$EXTERNAL_IDENTITY_FILE" ]]; then
    [[ -f "$EXTERNAL_IDENTITY_FILE" && -r "$EXTERNAL_IDENTITY_FILE" ]] || {
      printf 'external-linux: identity file is not readable: %s\n' "$EXTERNAL_IDENTITY_FILE" >&2
      return 4
    }
  fi
  if [[ "${UU_API_ACTION:-}" == check || "${UU_API_ACTION:-}" == update ]]; then
    [[ "${UU_API_EXPECTED_TARGET_KIND:-}" == external &&
      "${UU_API_EXPECTED_TARGET_ID:-}" == "$target" &&
      "${UU_API_EXPECTED_EXTERNAL_HOST:-}" == "$EXTERNAL_HOST" &&
      "${UU_API_EXPECTED_EXTERNAL_PORT:-22}" == "$EXTERNAL_PORT" &&
      "${UU_API_EXPECTED_EXTERNAL_USER:-root}" == "$EXTERNAL_USER" &&
      "${UU_API_EXPECTED_EXTERNAL_IDENTITY_FILE:-}" == "$EXTERNAL_IDENTITY_FILE" ]] || {
      printf 'API_TARGET_IDENTITY_MISMATCH: external target configuration changed before execution.\n' >&2
      return 46
    }
  fi
  if declare -f STATUS_MODEL_CAPTURE_TARGET_GENERATION >/dev/null 2>&1; then
    STATUS_MODEL_CAPTURE_TARGET_GENERATION "$target" || true
  fi
}

remote_check() {
  local apt_count_command apt_count_command_no_refresh rpm_count_command update_preflight_env=""
  [[ "${1:-check}" == update ]] && update_preflight_env='UU_EXTERNAL_UPDATE_PREFLIGHT=true '
  apt_count_command=$(APT_COUNT_REMOTE_COMMAND) || return 1
  apt_count_command_no_refresh=$(UU_APT_COUNT_SKIP_REFRESH=true APT_COUNT_REMOTE_COMMAND) || return 1
  rpm_count_command=$(RPM_COUNT_REMOTE_COMMAND) || return 1
  RUN_SSH_IDENTITY_FILE="$EXTERNAL_IDENTITY_FILE" RUN_SSH_COMMAND "$EXTERNAL_HOST" "$EXTERNAL_PORT" "$EXTERNAL_USER" \
    "${update_preflight_env}UU_EXTERNAL_TARGET_NAME=$EXTERNAL_TARGET UU_EXTERNAL_HELPER_PATH=$(printf '%q' "$EXTERNAL_HELPER_PATH") UU_EXTERNAL_HELPER_VERSION=$(printf '%q' "$EXTERNAL_HELPER_VERSION") UU_APT_COUNT_COMMAND=$(printf '%q' "$apt_count_command") UU_APT_COUNT_COMMAND_NO_REFRESH=$(printf '%q' "$apt_count_command_no_refresh") UU_RPM_COUNT_COMMAND=$(printf '%q' "$rpm_count_command") bash -s" <<'REMOTE_CHECK'
set -u
config=/etc/ultimate-updater/external.conf
config_value() {
  awk -F= -v wanted="$1" '$1 == wanted {v=substr($0,index($0,"=")+1); gsub(/^"|"$/,"",v); print v; exit}' "$config"
}
filter_match() {
  local specification="$1" candidate="$2" token
  specification=$(printf '%s' "$specification" | tr ',;|' '   ')
  for token in $specification; do
    [ "$(printf '%s' "$token" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')" ] && return 0
  done
  return 1
}
filter_allows() {
  local action="$1" candidate="$2" only_key exclude_key only exclude
  if [ "$action" = check ]; then only_key=ONLY_UPDATE_CHECK; exclude_key=EXCLUDE_UPDATE_CHECK; else only_key=ONLY; exclude_key=EXCLUDE; fi
  only=$(config_value "$only_key")
  exclude=$(config_value "$exclude_key")
  if [ -n "$only" ]; then filter_match "$only" "$candidate" || return 1; fi
  [ -z "$exclude" ] || ! filter_match "$exclude" "$candidate"
}
if [ ! -r /etc/os-release ]; then
  printf 'UU_RESULT|error|unknown|unknown|null|null||OS_RELEASE_UNAVAILABLE|/etc/os-release is unavailable\n'
  exit 20
fi
if [ ! -r "$config" ]; then
  printf 'UU_RESULT|error|unknown|unknown|null|null||EXTERNAL_CONFIG_MISSING|local External config is missing\n'
  exit 26
fi
if ! awk -F= '
  /^[[:space:]]*($|#)/ { next }
  {
    key=$1
    if (seen[key]++) { bad=1; next }
    value=substr($0,index($0,"=")+1)
    if (length(value) > 513 || value ~ /[\r\n]/) { bad=1; next }
    if (key == "schema_version") {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      if (value != "1" && value != "\"1\"") bad=1
    } else if (key != "ONLY_UPDATE_CHECK" && key != "EXCLUDE_UPDATE_CHECK" &&
               key != "ONLY" && key != "EXCLUDE") bad=1
  }
  END { exit((bad || !seen["schema_version"]) ? 1 : 0) }
' "$config"; then
  printf 'UU_RESULT|error|unknown|unknown|null|null||EXTERNAL_CONFIG_INVALID|local External config is invalid\n'
  exit 27
fi
if [ "${UU_EXTERNAL_UPDATE_PREFLIGHT:-false}" = true ]; then
  if ! filter_allows update "${UU_EXTERNAL_TARGET_NAME:-$(hostname)}"; then
    printf 'UU_RESULT|skipped|unknown|unknown|null|null||EXTERNAL_TARGET_FILTERED|excluded by local update filter\n'
    exit 0
  fi
elif ! filter_allows check "${UU_EXTERNAL_TARGET_NAME:-$(hostname)}"; then
  printf 'UU_RESULT|skipped|%s|%s|null|null||EXTERNAL_FILTERED|excluded by local check filter\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
  exit 0
fi
. /etc/os-release
id_lower=$(printf '%s %s' "${ID:-}" "${ID_LIKE:-}" | tr '[:upper:]' '[:lower:]')
case "$id_lower" in
  *debian*|*ubuntu*|*raspbian*) updater=apt ;;
  *rocky*|*rhel*|*almalinux*|*fedora*) updater=dnf ;;
  *) printf 'UU_RESULT|unsupported|%s|%s|null|null||UNSUPPORTED_OS|%s\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}" "${ID:-unknown}"; exit 21 ;;
esac
if ! command -v "$updater" >/dev/null 2>&1; then
  printf 'UU_RESULT|error|%s|%s|null|null|%s|%s_UNAVAILABLE|%s is unavailable\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}" "$updater" "${updater^^}" "$updater"
  exit 24
fi
if [ "$updater" = apt ]; then
  # APT metadata refresh is privileged because it writes /var/lib/apt/lists.
  # Root uses the normal command. A non-root External user must use the
  # root-owned, fixed-action helper installed by external-bootstrap; never
  # fall back to unrestricted sudo or stale cached counts.
  helper="${UU_EXTERNAL_HELPER_PATH:-/usr/local/sbin/ultimate-updater-external}"
  if [ "$(id -u)" -eq 0 ]; then
    apt_counts=$(bash -c "$UU_APT_COUNT_COMMAND") || {
      printf 'UU_RESULT|error|%s|%s|null|null|apt|APT_CHECK_FAILED|structured APT metadata query failed\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
      exit 25
    }
  else
    if ! command -v sudo >/dev/null 2>&1 || [ ! -f "$helper" ] || [ -L "$helper" ] ||
      [ "$(stat -c '%u %a' "$helper" 2>/dev/null || true)" != '0 755' ]; then
      printf 'UU_RESULT|error|%s|%s|null|null|apt|APT_REFRESH_PRIVILEGE_REQUIRED|non-root External user has no verified APT refresh helper\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
      exit 28
    fi
    helper_version=$($helper version 2>/dev/null || true)
    if [ "$helper_version" != "ultimate-updater-external ${UU_EXTERNAL_HELPER_VERSION:-1}" ]; then
      printf 'UU_RESULT|error|%s|%s|null|null|apt|APT_REFRESH_PRIVILEGE_REQUIRED|External APT refresh helper is unavailable\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
      exit 28
    fi
    if ! sudo -n "$helper" apt-refresh >/dev/null 2>&1; then
      printf 'UU_RESULT|error|%s|%s|null|null|apt|APT_REFRESH_PRIVILEGE_REQUIRED|External APT refresh privilege was not granted\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
      exit 28
    fi
    apt_counts=$(bash -c "$UU_APT_COUNT_COMMAND_NO_REFRESH") || {
      printf 'UU_RESULT|error|%s|%s|null|null|apt|APT_CHECK_FAILED|structured APT metadata query failed after refresh\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
      exit 25
    }
  fi
  if [ -z "$apt_counts" ]; then
    printf 'UU_RESULT|error|%s|%s|null|null|apt|APT_CHECK_FAILED|structured APT metadata query returned no result\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
    exit 25
  fi
  IFS='|' read -r apt_marker apt_total apt_normal apt_security apt_known apt_packages _ <<EOF
$apt_counts
EOF
  if [[ "$apt_marker" != APT_COUNTS || ! "$apt_total" =~ ^[0-9]+$ ||
    ! "$apt_normal" =~ ^[0-9]+$ || ! "$apt_security" =~ ^[0-9]+$ ||
    "$apt_known" != true || "$((apt_normal + apt_security))" -ne "$apt_total" ]]; then
    printf 'UU_RESULT|error|%s|%s|null|null|apt|APT_COUNT_INVALID|structured APT count result was invalid\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
    exit 25
  fi
  updates="$apt_total"
  reboot=false
  if [ -e "${UU_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}" ] ||
    [ -e "${UU_REBOOT_REQUIRED_PACKAGES_FILE:-/var/run/reboot-required.pkgs}" ]; then reboot=true; fi
else
  if [ "${UU_EXTERNAL_UPDATE_PREFLIGHT:-false}" = true ]; then
    refresh_manager=$(command -v dnf5 || command -v dnf || command -v yum || true)
    [ -n "$refresh_manager" ] || {
      printf 'UU_RESULT|error|%s|%s|null|null|dnf|RPM_REFRESH_UNAVAILABLE|no RPM metadata refresh command is available\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
      exit 24
    }
    if "$refresh_manager" -q check-update >/dev/null 2>&1; then
      refresh_rc=0
    else
      refresh_rc=$?
    fi
    if [ "$refresh_rc" -ne 0 ] && [ "$refresh_rc" -ne 100 ]; then
      printf 'UU_RESULT|error|%s|%s|null|null|dnf|RPM_REFRESH_FAILED|RPM metadata refresh failed (exit %s)\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}" "$refresh_rc"
      exit "$refresh_rc"
    fi
  fi
  rpm_counts=$(bash -c "$UU_RPM_COUNT_COMMAND") || {
    printf 'UU_RESULT|error|%s|%s|null|null|dnf|RPM_COUNT_FAILED|structured RPM metadata query failed\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
    exit 25
  }
  IFS='|' read -r rpm_marker rpm_status rpm_total rpm_normal rpm_security rpm_known _ <<EOF
$rpm_counts
EOF
  if [ "$rpm_marker" != UU_RPM_COUNTS ] || [ "$rpm_status" != ok ] ||
    ! printf '%s\n' "$rpm_total" | grep -Eq '^[0-9]+$' ||
    [ "$rpm_normal" != null ] || [ "$rpm_security" != null ] || [ "$rpm_known" != false ]; then
    printf 'UU_RESULT|error|%s|%s|null|null|dnf|RPM_COUNT_INVALID|structured RPM count result was invalid\n' "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}"
    exit 25
  fi
  updates="$rpm_total"
  reboot=null
  if command -v needs-restarting >/dev/null 2>&1; then
    needs-restarting -r >/dev/null 2>&1
    needs_restarting_status=$?
    case "$needs_restarting_status" in
      0) reboot=false ;;
      1) reboot=true ;;
      *) reboot=null ;;
    esac
  fi
fi
if [ "$updater" = apt ]; then
  printf 'UU_RESULT|ok|%s|%s|%s|%s|%s|||%s|%s|true|%s\n' \
    "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}" "$updates" "$reboot" "$updater" \
    "$apt_normal" "$apt_security" "${apt_packages:-}"
else
  printf 'UU_RESULT|ok|%s|%s|%s|%s|%s|||null|null|false|\n' \
    "${PRETTY_NAME:-unknown}" "${VERSION_ID:-}" "$updates" "$reboot" "$updater"
fi
REMOTE_CHECK
}

record_check_error() {
  local reachable="$1" status="$2" code="$3" message="$4"
  STATUS_MODEL_UPSERT "$EXTERNAL_TARGET" external ssh "$reachable" "" "" "" null null "$status" "$code" "$message"
}

check_target() {
  local result rc marker check_status os_name os_version updates reboot updater code message package_details_encoded package_details_json
  local normal_updates security_updates security_split_supported
  EXTERNAL_LAST_CHECK_STATUS=""
  EXTERNAL_LAST_CHECK_UPDATES=""
  EXTERNAL_LAST_CHECK_RC=0
  result=$(remote_check "${1:-check}" 2>&1)
  rc=$?
  EXTERNAL_LAST_CHECK_RC=$rc
  if [[ $rc -ne 0 && "$result" != UU_RESULT\|* ]]; then
    EXTERNAL_LAST_CHECK_STATUS=error
    code=$(CLASSIFY_SSH_EXIT "$rc")
    if [[ "$code" == SSH_TIMEOUT || "$code" == SSH_CONNECTION_FAILED ]]; then
      record_check_error false offline "$code" "SSH transport failed: $result"
    else
      record_check_error true error "$code" "Remote check command failed: $result"
    fi
    printf 'external-linux: %s: %s\n' "$EXTERNAL_TARGET" "$result" >&2
    return 1
  fi
  IFS='|' read -r marker check_status os_name os_version updates reboot updater code message \
    normal_updates security_updates security_split_supported package_details_encoded <<< "$result"
  if [[ "$marker" != UU_RESULT ]]; then
    EXTERNAL_LAST_CHECK_STATUS=error
    [[ "$EXTERNAL_LAST_CHECK_RC" -ne 0 ]] || EXTERNAL_LAST_CHECK_RC=1
    record_check_error true error REMOTE_CHECK_FAILED "Unexpected remote check response"
    return 1
  fi
  case "$check_status" in
    ok)
      local state=ok
      if [[ ! "$updates" =~ ^[0-9]+$ || "$updates" -lt 0 ]]; then
        EXTERNAL_LAST_CHECK_STATUS=error
        EXTERNAL_LAST_CHECK_RC=25
        record_check_error true error APT_COUNT_INVALID "Remote check returned an invalid package count" || true
        printf 'external-linux: %s: remote check returned an invalid package count\n' "$EXTERNAL_TARGET" >&2
        return 1
      fi
      EXTERNAL_LAST_CHECK_STATUS=ok
      EXTERNAL_LAST_CHECK_UPDATES="$updates"
      [[ "$updates" -gt 0 || "$reboot" == true ]] && state=updates_available
      package_details_json=""
      if [[ -n "$package_details_encoded" ]]; then
        package_details_json=$(printf '%s' "$package_details_encoded" | base64 -d 2>/dev/null || true)
      elif [[ "$updates" == 0 ]]; then
        package_details_json='[]'
      fi
      STATUS_MODEL_UPSERT "$EXTERNAL_TARGET" external ssh true "$os_name" "$os_version" "$updater" \
        "$updates" "$reboot" "$state" "" "" "$normal_updates" "$security_updates" "$security_split_supported" now "" "" "$package_details_json" || {
          EXTERNAL_LAST_CHECK_STATUS=error
          EXTERNAL_LAST_CHECK_RC=43
          return 1
        }
      printf '%s: %s, %s updates, reboot_required=%s\n' "$EXTERNAL_TARGET" "$os_name" "$updates" "$reboot"
      ;;
    unsupported|error)
      EXTERNAL_LAST_CHECK_STATUS="$check_status"
      [[ "$check_status" != unsupported || "$EXTERNAL_LAST_CHECK_RC" -ne 0 ]] || EXTERNAL_LAST_CHECK_RC=21
      [[ "$check_status" != error || "$EXTERNAL_LAST_CHECK_RC" -ne 0 ]] || EXTERNAL_LAST_CHECK_RC=1
      STATUS_MODEL_UPSERT "$EXTERNAL_TARGET" external ssh true "$os_name" "$os_version" "" null null "$check_status" "${code:-REMOTE_CHECK_FAILED}" "${message:-Remote check failed}" || {
        EXTERNAL_LAST_CHECK_STATUS=error
        EXTERNAL_LAST_CHECK_RC=43
        return 1
      }
      printf 'external-linux: %s: %s\n' "$EXTERNAL_TARGET" "${message:-Remote check failed}" >&2
      return 1
      ;;
    skipped)
      EXTERNAL_LAST_CHECK_STATUS=skipped
      STATUS_MODEL_UPSERT "$EXTERNAL_TARGET" external ssh true "$os_name" "$os_version" "$updater" null null not_checked "$code" "$message" || {
        EXTERNAL_LAST_CHECK_STATUS=error
        EXTERNAL_LAST_CHECK_RC=43
        return 1
      }
      printf '%s: check skipped by local External filter\n' "$EXTERNAL_TARGET"
      ;;
    *)
      record_check_error true error REMOTE_CHECK_FAILED "Unknown remote check status: $check_status"
      return 1
      ;;
  esac
}

remote_update() {
  local remote_script api_action='none' api_reboot_allowed='true' completion_marker="UU_EXTERNAL_UPDATE_DONE_${1:-}"
  local helper_path_q helper_version_q target_name_q headless_q api_action_q api_reboot_allowed_q completion_marker_q
  if [[ "${UU_API_ACTION:-}" == update ]]; then
    api_action=update
    api_reboot_allowed=false
  fi
  remote_script=$(cat <<'REMOTE_UPDATE'
set -u
helper=__EXTERNAL_HELPER_PATH__
expected_version=__EXTERNAL_HELPER_VERSION__
target_name=__EXTERNAL_TARGET_NAME__
effective_headless=__UU_EFFECTIVE_HEADLESS__
api_action=__UU_API_ACTION__
api_reboot_allowed=__UU_API_REBOOT_ALLOWED__
completion_marker=__UU_EXTERNAL_COMPLETION_MARKER__
config=/etc/ultimate-updater/external.conf
if [ ! -r "$config" ] || ! awk -F= '
  /^[[:space:]]*($|#)/ { next }
  {
    key=$1
    if (seen[key]++) { bad=1; next }
    value=substr($0,index($0,"=")+1)
    if (length(value) > 513 || value ~ /[\r\n]/) { bad=1; next }
    if (key == "schema_version") {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      if (value != "1" && value != "\"1\"") bad=1
    } else if (key != "ONLY_UPDATE_CHECK" && key != "EXCLUDE_UPDATE_CHECK" &&
               key != "ONLY" && key != "EXCLUDE") bad=1
  }
  END { exit((bad || !seen["schema_version"]) ? 1 : 0) }
' "$config"; then
  printf 'EXTERNAL_CONFIG_INVALID\n' >&2
  exit 27
fi
config_value() {
  awk -F= -v wanted="$1" '$1 == wanted {v=substr($0,index($0,"=")+1); gsub(/^"|"$/,"",v); print v; exit}' "$config"
}
filter_match() {
  local specification="$1" candidate="$2" token
  specification=$(printf '%s' "$specification" | tr ',;|' '   ')
  for token in $specification; do
    [ "$(printf '%s' "$token" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')" ] && return 0
  done
  return 1
}
only=$(config_value ONLY)
exclude=$(config_value EXCLUDE)
if [ -n "$only" ]; then
  filter_match "$only" "$target_name" || { printf 'EXTERNAL_FILTERED: excluded by local update filter\n'; exit 0; }
fi
if [ -n "$exclude" ] && filter_match "$exclude" "$target_name"; then
  printf 'EXTERNAL_FILTERED: excluded by local update filter\n'
  exit 0
fi
[ -x "$helper" ] || { printf 'EXTERNAL_HELPER_MISSING\n' >&2; exit 31; }
version=$($helper version 2>/dev/null) || { printf 'EXTERNAL_HELPER_UNAVAILABLE\n' >&2; exit 32; }
[ "$version" = "ultimate-updater-external $expected_version" ] || {
  printf 'EXTERNAL_HELPER_OUTDATED\n' >&2
  exit 33
}
if [ "$(id -u)" -eq 0 ]; then
  if UU_EFFECTIVE_HEADLESS="$effective_headless" UU_API_ACTION="$api_action" \
    UU_API_REBOOT_ALLOWED="$api_reboot_allowed" "$helper" update; then
    update_rc=0
  else
    update_rc=$?
  fi
else
  if ! command -v sudo >/dev/null 2>&1; then
    printf 'EXTERNAL_SUDO_UNAVAILABLE\n' >&2
    exit 23
  fi
  if sudo -n env UU_EFFECTIVE_HEADLESS="$effective_headless" \
    UU_API_ACTION="$api_action" UU_API_REBOOT_ALLOWED="$api_reboot_allowed" "$helper" update; then
    update_rc=0
  else
    update_rc=$?
  fi
fi
printf '%s|%s\n' "$completion_marker" "$update_rc"
exit "$update_rc"
REMOTE_UPDATE
  )
  printf -v helper_path_q '%q' "$EXTERNAL_HELPER_PATH"
  printf -v helper_version_q '%q' "$EXTERNAL_HELPER_VERSION"
  printf -v target_name_q '%q' "$EXTERNAL_TARGET"
  printf -v headless_q '%q' "$UU_EFFECTIVE_HEADLESS"
  printf -v api_action_q '%q' "$api_action"
  printf -v api_reboot_allowed_q '%q' "$api_reboot_allowed"
  printf -v completion_marker_q '%q' "$completion_marker"
  remote_script=${remote_script//__EXTERNAL_HELPER_PATH__/$helper_path_q}
  remote_script=${remote_script//__EXTERNAL_HELPER_VERSION__/$helper_version_q}
  remote_script=${remote_script//__EXTERNAL_TARGET_NAME__/$target_name_q}
  remote_script=${remote_script//__UU_EFFECTIVE_HEADLESS__/$headless_q}
  remote_script=${remote_script//__UU_API_ACTION__/$api_action_q}
  remote_script=${remote_script//__UU_API_REBOOT_ALLOWED__/$api_reboot_allowed_q}
  remote_script=${remote_script//__UU_EXTERNAL_COMPLETION_MARKER__/$completion_marker_q}
  UU_EXTERNAL_UPDATE_COMPLETION_MARKER="$completion_marker" \
    RUN_SSH_IDENTITY_FILE="$EXTERNAL_IDENTITY_FILE" \
    RUN_SSH_COMMAND "$EXTERNAL_HOST" "$EXTERNAL_PORT" "$EXTERNAL_USER" 'bash -s' <<< "$remote_script"
}

update_target() {
  local output rc code operation_id="${UU_PACKAGE_MUTATION_OPERATION_ID:-}" pending_before="" check_rc=0
  local post_check_rc=0 warning_rc="${UU_UPDATE_WARNING_RC:-10}" completion_marker="" remote_rc=""
  local invalidation_output="" invalidation_rc=0
  local -a safety_args=("$EXTERNAL_SAFETY_SCRIPT" check "$EXTERNAL_TARGET")
  if [[ "${UU_EXTERNAL_BACKUP_OVERRIDE:-false}" == true ]]; then
    safety_args+=(--override)
  fi
  # A cached controller count is not an update baseline. Refresh the remote
  # package view first, bypassing check-only filters but honoring the target's
  # update filter. This also distinguishes a genuine no-op from stale zero.
  check_target update || check_rc=$?
  case "$EXTERNAL_LAST_CHECK_STATUS" in
    skipped)
      STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" skipped 10 "" "" "" "" \
        EXTERNAL_TARGET_FILTERED "Target is excluded by its local update filter." || return 43
      printf '%s: update skipped by local External filter\n' "$EXTERNAL_TARGET"
      STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "${UU_UPDATE_WARNING_RC:-10}" || true
      return "${UU_UPDATE_WARNING_RC:-10}"
      ;;
    unsupported)
      STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" unsupported 21 "" "" "" "" \
        UNSUPPORTED_GUEST_OS "Target operating system is not supported." || return 43
      printf '%s: update unsupported\n' "$EXTERNAL_TARGET"
      STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "${UU_UPDATE_WARNING_RC:-10}" || true
      return "${UU_UPDATE_WARNING_RC:-10}"
      ;;
    error)
      rc="$EXTERNAL_LAST_CHECK_RC"
      [[ "$rc" -gt 0 ]] || rc=1
      STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" failed "$rc" || return 43
      printf 'external-linux: %s: fresh package check failed (exit code %s)\n' "$EXTERNAL_TARGET" "$rc" >&2
      return "$rc"
      ;;
    ok) pending_before="$EXTERNAL_LAST_CHECK_UPDATES" ;;
    *)
      STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" failed 43 || return 43
      printf 'external-linux: %s: fresh package check result was unavailable\n' "$EXTERNAL_TARGET" >&2
      return 43
      ;;
  esac
  [[ "$check_rc" -eq 0 || "$EXTERNAL_LAST_CHECK_STATUS" != ok ]] || return 43
  if [[ "$pending_before" == 0 ]]; then
    STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" skipped 10 "" "" "" 0 \
      NO_UPDATES_AVAILABLE "No package updates were available in the fresh remote check." || return 43
    printf '✅ %s: up to date; no package mutation was required\n' "$EXTERNAL_TARGET"
    STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "${UU_UPDATE_WARNING_RC:-10}" || true
    return "${UU_UPDATE_WARNING_RC:-10}"
  fi
  [[ "$pending_before" =~ ^[0-9]+$ ]] || return 43
  [[ -x "$EXTERNAL_SAFETY_SCRIPT" ]] || {
    printf 'External update blocked: backup safety component is unavailable.\n' >&2
    STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" failed 42 "" "" "" "$pending_before" || return 43
    return 42
  }
  STATUS_MODEL_TRACE_EVENT external_before_update "$EXTERNAL_TARGET" "" || true
  if "${safety_args[@]}"; then
    :
  else
    rc=$?
    STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" failed "$rc" "" "" "" "$pending_before" || return 43
    return "$rc"
  fi
  [[ -n "$operation_id" ]] || operation_id=$(STATUS_MODEL_NEW_OPERATION_ID) || return 43
  if declare -f STATUS_MODEL_INVALIDATE_PACKAGE_DATA >/dev/null 2>&1; then
    if invalidation_output=$(STATUS_MODEL_INVALIDATE_PACKAGE_DATA \
      "$EXTERNAL_TARGET" external "" "$operation_id" 2>&1); then
      :
    else
      invalidation_rc=$?
      [[ -z "$invalidation_output" ]] || printf '%s\n' "$invalidation_output" >&2
      if [[ "$invalidation_output" == *'reason=external_status_record_missing'* ]]; then
        printf 'External update blocked: %s has no registered status record. Run a successful check for this target, then retry.\n' \
          "$EXTERNAL_TARGET" >&2
      elif [[ "$invalidation_output" == *'reason=target_identity_mismatch_or_ambiguous'* ]]; then
        printf 'External update blocked: the saved status identity for %s is ambiguous or inconsistent.\n' \
          "$EXTERNAL_TARGET" >&2
      elif [[ "$invalidation_output" == *'reason=status_unreadable_or_invalid'* ||
        "$invalidation_output" == *'reason=status_target_list_invalid'* ]]; then
        printf 'External update blocked: the saved status data for %s could not be safely validated.\n' \
          "$EXTERNAL_TARGET" >&2
      else
        printf 'External update blocked: package freshness could not be invalidated (status model exit %s).\n' \
          "$invalidation_rc" >&2
      fi
      return 43
    fi
  else
    printf 'External update blocked: package freshness invalidation is unavailable.\n' >&2
    return 43
  fi
  completion_marker="UU_EXTERNAL_UPDATE_DONE_${operation_id}"
  output=$(remote_update "$operation_id" 2>&1)
  rc=$?
  remote_rc=$(printf '%s\n' "$output" | awk -F'|' -v marker="$completion_marker" \
    '$1 == marker && $2 ~ /^[0-9]+$/ { value=$2; count++ } END { if (count == 1) print value; else exit 1 }') || remote_rc=""
  if [[ -n "$remote_rc" ]]; then
    # The operation-scoped completion record distinguishes a remote helper
    # that returned 124 from a local SSH timeout with the same status code.
    # Trust the remote exit only when the exact marker is present once.
    rc="$remote_rc"
  elif [[ "$rc" -eq 255 || "$rc" -eq 124 ]]; then
    # SSH transport loss or the local bounded SSH timeout leaves the remote
    # package process state unknown. Retain the reservation and do not probe.
    STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" failed "$rc" "" \
      "" "" "$pending_before" || return 43
    if declare -f STATUS_MODEL_RETAIN_UNRESOLVED_PACKAGE_MUTATION >/dev/null 2>&1; then
      if ! STATUS_MODEL_RETAIN_UNRESOLVED_PACKAGE_MUTATION \
        "$EXTERNAL_TARGET" external "" "$operation_id"; then
        printf 'External mutation reservation could not be revalidated after transport loss; operation=%s.\n' \
          "$operation_id" >&2
        return 43
      fi
    else
      printf 'External mutation reservation could not be revalidated after transport loss; status-model helper is unavailable.\n' >&2
      return 43
    fi
    printf 'external-linux: %s: remote update completion is unverified (SSH/timeout exit code %s); mutation reservation retained. %s\n' \
      "$EXTERNAL_TARGET" "$rc" "$output" >&2
    STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "$rc" || true
    return "$rc"
  fi
  if declare -f STATUS_MODEL_COMPLETE_PACKAGE_MUTATION >/dev/null 2>&1; then
    STATUS_MODEL_COMPLETE_PACKAGE_MUTATION "$EXTERNAL_TARGET" external "" "$operation_id" || return 43
  fi
  # A non-255 SSH result proves the remote helper returned. Refresh the
  # target after that process boundary even on failure: autoremove may have
  # completed partially before returning an error. The original update result
  # is written after this observation so a successful check cannot mask it.
  if STATUS_MODEL_CAPTURE_TARGET_GENERATION "$EXTERNAL_TARGET"; then
    check_target update || post_check_rc=$?
  else
    post_check_rc=43
    printf 'External post-update check could not capture the completed mutation generation for %s; package freshness remains invalidated.\n' \
      "$EXTERNAL_TARGET" >&2
  fi
  if [[ $rc -eq 0 ]]; then
    if [[ "$output" == *EXTERNAL_FILTERED* ]]; then
      STATUS_MODEL_TRACE_EVENT external_before_result_write "$EXTERNAL_TARGET" "" || true
      STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" skipped 10 "" "" "" "" \
        EXTERNAL_TARGET_FILTERED "Target was excluded by its local update filter before mutation."
      local result_rc=$?
      STATUS_MODEL_TRACE_EVENT external_result_write_rc "$EXTERNAL_TARGET" "$result_rc" || true
      STATUS_MODEL_TRACE_EVENT external_after_result_write "$EXTERNAL_TARGET" "" || true
      [[ "$result_rc" -eq 0 ]] || return 43
      printf '%s: update skipped by local External filter\n' "$EXTERNAL_TARGET"
      STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "${UU_UPDATE_WARNING_RC:-10}" || true
      return "${UU_UPDATE_WARNING_RC:-10}"
    fi
    if [[ "$output" == *'UU_RESULT|unsupported|'* ]]; then
      STATUS_MODEL_TRACE_EVENT external_before_result_write "$EXTERNAL_TARGET" "" || true
      STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" unsupported 21 "" "" "" "$pending_before"
      local result_rc=$?
      STATUS_MODEL_TRACE_EVENT external_result_write_rc "$EXTERNAL_TARGET" "$result_rc" || true
      STATUS_MODEL_TRACE_EVENT external_after_result_write "$EXTERNAL_TARGET" "" || true
      [[ "$result_rc" -eq 0 ]] || return 43
      printf '%s: update unsupported\n' "$EXTERNAL_TARGET"
      STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "${UU_UPDATE_WARNING_RC:-10}" || true
      return "${UU_UPDATE_WARNING_RC:-10}"
    fi
    if [[ "$post_check_rc" -ne 0 ]]; then
      printf 'External package update completed, but its post-update status refresh failed (exit code %s).\n' \
        "$post_check_rc" >&2
      STATUS_MODEL_TRACE_EVENT external_before_result_write "$EXTERNAL_TARGET" "" || true
      STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" completed_with_warnings 0 \
        "" "" "" "$pending_before" || return 43
      STATUS_MODEL_TRACE_EVENT external_after_result_write "$EXTERNAL_TARGET" "" || true
      STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "$warning_rc" || true
      return "$warning_rc"
    fi
    STATUS_MODEL_TRACE_EVENT external_before_result_write "$EXTERNAL_TARGET" "" || true
    STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" success 0 "" "" "" "$pending_before"
    local result_rc=$?
    STATUS_MODEL_TRACE_EVENT external_result_write_rc "$EXTERNAL_TARGET" "$result_rc" || true
    STATUS_MODEL_TRACE_EVENT external_after_result_write "$EXTERNAL_TARGET" "" || true
    [[ "$result_rc" -eq 0 ]] || return 43
    printf '%s: update completed successfully\n' "$EXTERNAL_TARGET"
    if [[ "$pending_before" == 0 ]]; then
      STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "${UU_UPDATE_WARNING_RC:-10}" || true
      return "${UU_UPDATE_WARNING_RC:-10}"
    fi
    STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" 0 || true
    return 0
  fi
  code=$(CLASSIFY_SSH_EXIT "$rc")
  STATUS_MODEL_TRACE_EVENT external_before_result_write "$EXTERNAL_TARGET" "" || true
  STATUS_MODEL_UPDATE_RESULT "$EXTERNAL_TARGET" failed "$rc" "" \
    "" "" "$pending_before"
  local result_rc=$?
  STATUS_MODEL_TRACE_EVENT external_result_write_rc "$EXTERNAL_TARGET" "$result_rc" || true
  STATUS_MODEL_TRACE_EVENT external_after_result_write "$EXTERNAL_TARGET" "" || true
  printf 'external-linux: %s: update failed (%s): %s\n' "$EXTERNAL_TARGET" "$code" "$output" >&2
  STATUS_MODEL_TRACE_EVENT external_returned "$EXTERNAL_TARGET" "$rc" || true
  return "$rc"
}

main() {
  local action target
  if [[ $# -eq 1 ]]; then action=update; target="$1"; elif [[ $# -eq 2 && "$1" == check ]]; then action=check; target="$2"; else usage >&2; return 2; fi
  load_target "$target" || return $?
  case "$action" in check) check_target ;; update) update_target ;; esac
}

main "$@"
