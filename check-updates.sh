#!/bin/bash

#################
# Check Updates #
#################

# shellcheck disable=SC2034,SC2086,SC2100,SC2317

VERSION="2.1"

CHECK_FAILURE=0
INITIAL_INVENTORY=false
PACKAGE_DETAILS_JSON=""
[[ "${UU_JOB_SOURCE:-}" == initial-inventory ]] && INITIAL_INVENTORY=true

#Variable / Function
# LOCAL_FILES may intentionally point at the run-scoped helper directory used
# by central remote checks; the legacy path consumers below are kept intact.
LOCAL_FILES="${LOCAL_FILES:-/etc/ultimate-updater}"
CONFIG_FILE="${CONFIG_FILE:-$LOCAL_FILES/update.conf}"
TEMP_STATE_DIR="${UU_TEMP_STATE_DIR:-$LOCAL_FILES/temp}"
JOB_RUNTIME_WORK_DIR="${UU_JOB_WORK_DIR:-}"
CHECK_RUNTIME_OWNED=false
CHECK_OUTPUT_FILE="${UU_CHECK_OUTPUT_FILE:-$LOCAL_FILES/check-output}"
MAIL_OUTPUT_FILE="${UU_MAIL_OUTPUT_FILE:-$LOCAL_FILES/mail-output}"
CHECK_TEMP_DIR="${UU_CHECK_TEMP_DIR:-$TEMP_STATE_DIR/check}"

TARGET_RUNTIME_FILE="${TARGET_RUNTIME_FILE:-$LOCAL_FILES/target-runtime.sh}"
if [[ -f "$TARGET_RUNTIME_FILE" ]]; then
  # shellcheck disable=SC1090,SC1091
  . "$TARGET_RUNTIME_FILE"
else
  # These indirect transport calls are used by the legacy-compatible paths
  # below when an older installation has no shared runtime helper yet.
  # shellcheck disable=SC2317,SC2329
  RUN_LOCAL_COMMAND() { "$@"; }
  RUN_PCT_COMMAND() { local target_id="$1"; shift; timeout "${UU_CHECK_PCT_COMMAND_TIMEOUT:-120}" pct exec "$target_id" -- "$@"; }
  # Checks must fail fast for offline fixtures.  The update/dispatch runtime
  # keeps its separate, longer SSH and pct-exec timeouts in target-runtime.sh.
  # shellcheck disable=SC2317,SC2329
  RUN_SSH_COMMAND() { local host="$1" port="$2" user="$3"; shift 3; timeout "${UU_CHECK_SSH_COMMAND_TIMEOUT:-15}" ssh -q -o BatchMode=yes -o ConnectTimeout=5 -p "$port" "$user@$host" "$@"; }
  REFRESH_APT_PACKAGE_LISTS() {
    local refresh_output refresh_rc
    refresh_output=$(RUN_LOCAL_COMMAND timeout "${UU_CHECK_APT_UPDATE_TIMEOUT:-120}" \
      env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -y 2>&1)
    refresh_rc=$?
    if [[ "$refresh_rc" -ne 0 ]]; then
      SECURITY_APT_UPDATES=null; NORMAL_APT_UPDATES=null; APT_COUNTS_TOTAL=null
      printf 'UU_PACKAGE_CHECK_FAILURE phase=apt-index-refresh exit_code=%s\n' "$refresh_rc" >&2
      [[ -z "$refresh_output" ]] || printf '%s\n' "$refresh_output" >&2
      return "$refresh_rc"
    fi
    [[ "${DEBUG:-false}" == true && -n "$refresh_output" ]] && printf '%s\n' "$refresh_output"
    return 0
  }
  READ_APT_UPDATE_COUNTS() {
    local script="${APT_COUNT_SHELL_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/apt-count.sh}"
    local python_script="${APT_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/apt-count.py}"
    local result
    REFRESH_APT_PACKAGE_LISTS || return 1
    if [[ ! -f "$script" ]]; then
      result=$(UU_PACKAGE_DETAILS=1 UU_INCLUDE_PHASED_UPDATES="${INCLUDE_PHASED_UPDATES:-false}" python3 "$python_script") || {
        SECURITY_APT_UPDATES=null; NORMAL_APT_UPDATES=null; APT_COUNTS_TOTAL=null; return 1
      }
    else
      result=$(UU_PACKAGE_DETAILS=1 UU_INCLUDE_PHASED_UPDATES="${INCLUDE_PHASED_UPDATES:-false}" APT_COUNT_PYTHON_SCRIPT="$python_script" sh "$script") || {
        SECURITY_APT_UPDATES=null; NORMAL_APT_UPDATES=null; APT_COUNTS_TOTAL=null; return 1
      }
    fi
    if [[ -z "$result" ]]; then
      SECURITY_APT_UPDATES=null; NORMAL_APT_UPDATES=null; APT_COUNTS_TOTAL=null; return 1
    fi
    PARSE_APT_UPDATE_COUNTS "$result"
  }
  PARSE_APT_UPDATE_COUNTS() {
    local result="$1" total normal security known details
    IFS='|' read -r _ total normal security known details _ <<<"$result"
    if [[ ! "$total" =~ ^[0-9]+$ || ! "$normal" =~ ^[0-9]+$ ||
      ! "$security" =~ ^[0-9]+$ || "$known" != true ]]; then
      SECURITY_APT_UPDATES=null; NORMAL_APT_UPDATES=null; APT_COUNTS_TOTAL=null; return 1
    fi
    APT_COUNTS_TOTAL="$total"; NORMAL_APT_UPDATES="$normal"; SECURITY_APT_UPDATES="$security"
    PARSE_PACKAGE_DETAILS "$details" "$total"
    [[ $((normal + security)) -eq $total ]]
  }
  PARSE_PACKAGE_DETAILS() {
    local encoded="${1:-}" total="${2:-}" normalized
    PACKAGE_DETAILS_JSON=""
    if [[ "$total" == 0 ]]; then PACKAGE_DETAILS_JSON='[]'; fi
    [[ -n "$encoded" ]] || return 0
    normalized=$(printf '%s' "$encoded" | python3 -c '
import base64
import json
import sys
try:
    total = int(sys.argv[1])
    items = json.loads(base64.b64decode(sys.stdin.buffer.read().strip(), validate=True).decode("utf-8"))
    if not isinstance(items, list) or len(items) != total or len(items) > 10000:
        raise ValueError
    output = []
    for item in items:
        if not isinstance(item, dict) or set(item) != {"name", "old_version", "new_version"}:
            raise ValueError
        values = {key: item[key] for key in ("name", "old_version", "new_version")}
        if any(not isinstance(value, str) or not value or len(value) > 512 or
               any(ord(char) < 32 for char in value) for value in values.values()):
            raise ValueError
        output.append(values)
    print(json.dumps(output, ensure_ascii=False, separators=(",", ":")))
except Exception:
    raise SystemExit(1)
' "$total" 2>/dev/null) || return 0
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
  PARSE_RPM_UPDATE_COUNTS() {
    local result="$1" marker status total normal security known details
    IFS='|' read -r marker status total normal security known details _ <<<"$result"
    if [[ "$marker" != UU_RPM_COUNTS || "$status" != ok || ! "$total" =~ ^[0-9]+$ ||
      "$normal" != null || "$security" != null || "$known" != false ]]; then
      RPM_COUNTS_TOTAL=null; return 1
    fi
    RPM_COUNTS_TOTAL="$total"; PARSE_PACKAGE_DETAILS "$details" "$total"
  }
  RPM_COUNT_REMOTE_COMMAND() {
    local script="${RPM_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/rpm-count.py}" encoded
    encoded=$(base64 -w0 "$script") || return 1
    printf 'python3 -c %q' "import base64;exec(base64.b64decode('$encoded'))"
  }
  PARSE_PACKAGE_UPDATE_COUNTS() {
    local result="$1" marker status manager total normal security known details
    IFS='|' read -r marker status manager total normal security known details _ <<<"$result"
    if [[ "$marker" != UU_PACKAGE_COUNTS || "$status" != ok || ! "$total" =~ ^[0-9]+$ ||
      "$normal" != null || "$security" != null || "$known" != false ]]; then
      PACKAGE_COUNTS_TOTAL=null; return 1
    fi
    PACKAGE_COUNTS_TOTAL="$total"; PARSE_PACKAGE_DETAILS "$details" "$total"
  }
  PACKAGE_COUNT_REMOTE_COMMAND() {
    local manager="$1" script="${PACKAGE_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/package-count.sh}" encoded
    encoded=$(base64 -w0 "$script") || return 1
    printf 'printf %%s %q | base64 -d | sh -s -- %q' "$encoded" "$manager"
  }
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

# Preserve compatibility with older installations that do not yet have the
# shared runtime helper.  Current check and update paths use the same helper
# from target-runtime.sh.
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

# The shared runtime helper deliberately keeps a longer timeout for update
# dispatches.  A check must use its own short timeout for offline fixtures.
# shellcheck disable=SC2317,SC2329
RUN_SSH_COMMAND() {
  local host="$1" port="$2" user="$3"
  shift 3
  timeout "${UU_CHECK_SSH_COMMAND_TIMEOUT:-15}" ssh "${INTERNAL_SSH_ARGS[@]}" -p "$port" "$user@$host" "$@"
}

CLUSTER_TARGET_FILE="${CLUSTER_TARGET_FILE:-$LOCAL_FILES/cluster-target.sh}"
if [[ -f "$CLUSTER_TARGET_FILE" ]]; then
  # shellcheck disable=SC1090
  . "$CLUSTER_TARGET_FILE"
fi

API_CHECK_TARGET_IDENTITY_GUARD() {
  [[ "${UU_API_ACTION:-}" == check ]] || return 0
  local target="$1" kind="$2"
  [[ -n "${UU_API_EXPECTED_TARGET_ID:-}" &&
    ( "${UU_API_EXPECTED_TARGET_ID}" == "$target" || "${UU_API_EXPECTED_TARGET_ID}" == "guest:$target" ) ]] || return 46
  case "${UU_API_EXPECTED_TARGET_KIND:-}" in
    lxc|container) [[ "$kind" == lxc ]] || return 46 ;;
    vm) [[ "$kind" == vm ]] || return 46 ;;
    *) return 46 ;;
  esac
  declare -f cluster_target_api_identity_matches >/dev/null 2>&1 || return 46
  cluster_target_api_identity_matches "$target" "$kind" \
    "${UU_API_EXPECTED_TARGET_NODE:-}" "${UU_API_EXPECTED_TARGET_LOCAL:-remote}"
}

API_CHECK_NODE_IDENTITY_GUARD() {
  [[ "${UU_API_ACTION:-}" == check ]] || return 0
  [[ "${UU_API_EXPECTED_TARGET_KIND:-}" == host &&
    "${UU_API_EXPECTED_TARGET_NODE:-}" == "$(hostname -s 2>/dev/null || hostname)" ]] || return 46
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

STATUS_MODEL_SCRIPT="${STATUS_MODEL_SCRIPT:-$LOCAL_FILES/status-model.sh}"
WINDOWS_UPDATE_FILE="${WINDOWS_UPDATE_FILE:-$LOCAL_FILES/windows-update.sh}"
if [[ -f "$WINDOWS_UPDATE_FILE" ]]; then
  # shellcheck disable=SC1090
  . "$WINDOWS_UPDATE_FILE"
fi

# Optional additive machine-readable status output. Older installations can
# continue without the helper until their next updater update.
if [[ -f "$STATUS_MODEL_SCRIPT" ]]; then
  # shellcheck disable=SC1090,SC1091
  . "$STATUS_MODEL_SCRIPT"
else
  STATUS_MODEL_INIT() { :; }
  STATUS_MODEL_RECORD() { :; }
  STATUS_MODEL_IMPORT_FILE() { :; }
  STATUS_MODEL_FINISH() { :; }
  # Retain diagnostic output for an older installation that does not yet have
  # the optional status-model module. Current installations use the shared
  # implementation from status-model.sh.
  STATUS_MODEL_DIAGNOSTIC() {
    local message="$*"
    if [[ -n "${STATUS_MODEL_DIAGNOSTICS_FILE:-}" ]]; then
      printf '%s\n' "$message" >> "$STATUS_MODEL_DIAGNOSTICS_FILE" 2>/dev/null || true
    fi
    [[ "${DEBUG:-false}" != true ]] || printf '%s\n' "$message" >&2
  }
fi

PERSIST_REMOTE_WORKER_PROVENANCE_FROM_FILE() {
  local diagnostics_file="$1" wanted_target="$2" wanted_kind="$3" wanted_node="$4"
  local line controller_commit installed_commit worker_commit operation_id runner matched=false
  [[ -n "${UU_JOB_UNIT:-}" && -r "$diagnostics_file" ]] || return 0
  runner="${UU_JOB_RUNNER:-$LOCAL_FILES/job-runner.sh}"
  [[ -x "$runner" ]] || {
    STATUS_MODEL_DIAGNOSTIC "REMOTE_WORKER_PROVENANCE_PERSIST_FAILED target=$wanted_target owner_node=$wanted_node reason=runner_unavailable"
    return 1
  }
  while IFS= read -r line; do
    if [[ "$line" =~ ^REMOTE_WORKER_PROVENANCE\ target=([^[:space:]]+)\ kind=(host|lxc|vm)\ owner_node=([A-Za-z0-9][A-Za-z0-9_.-]{0,62})\ controller_commit=(unknown|[0-9a-f]{40})\ remote_installed_commit=(unknown|[0-9a-f]{40})\ worker_commit=(unknown|[0-9a-f]{40})$ ]]; then
      local provenance_target="${BASH_REMATCH[1]}" provenance_kind="${BASH_REMATCH[2]}"
      local provenance_node="${BASH_REMATCH[3]}"
      controller_commit="${BASH_REMATCH[4]}"
      installed_commit="${BASH_REMATCH[5]}"
      worker_commit="${BASH_REMATCH[6]}"
      [[ "$provenance_target" == "$wanted_target" && "$provenance_kind" == "$wanted_kind" &&
        "$provenance_node" == "$wanted_node" ]] || continue
      matched=true
      operation_id="${UU_JOB_OPERATION_ID:-none}"
      UU_JOB_STATE_DIR="${UU_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}" \
        "$runner" record-worker-provenance "$UU_JOB_UNIT" "$wanted_target" "$wanted_kind" \
        "$wanted_node" "$operation_id" "$controller_commit" "$installed_commit" "$worker_commit" || {
          STATUS_MODEL_DIAGNOSTIC "REMOTE_WORKER_PROVENANCE_PERSIST_FAILED target=$wanted_target owner_node=$wanted_node job=$UU_JOB_UNIT"
          return 1
        }
      STATUS_MODEL_DIAGNOSTIC "REMOTE_WORKER_PROVENANCE_PERSISTED target=$wanted_target owner_node=$wanted_node job=$UU_JOB_UNIT worker_commit=$worker_commit"
    fi
  done < "$diagnostics_file"
  if [[ "$matched" != true ]]; then
    STATUS_MODEL_DIAGNOSTIC "REMOTE_WORKER_PROVENANCE_MISSING target=$wanted_target owner_node=$wanted_node"
    return 1
  fi
}

# The aggregate runner uses run-scoped sidecars to distinguish a central
# lifecycle failure from a completed collection containing target-level
# errors. The authoritative status.json remains shared and lock-protected.
mark_check_hard_failure() {
  : > "$CHECK_HARD_FAILURE_FILE" 2>/dev/null || true
}

STATUS_MODEL_GLOBAL_SCOPE_IS_PARTIAL() {
  [[ "${UU_GLOBAL_CHECK:-false}" == true ]] || return 1
  [[ -n "${ONLY:-}" || -n "${EXCLUDED:-}" ]] && return 0
  [[ "${WITH_HOST:-true}" == true && "${WITH_LXC:-true}" == true && "${WITH_VM:-true}" == true ]] || return 0
  if [[ "${USE_INTERNAL_TARGET_SELECTION:-false}" == true &&
    -r "${UU_TARGET_SELECTION_FILE:-$LOCAL_FILES/target-selection.json}" ]]; then
    python3 - "${UU_TARGET_SELECTION_FILE:-$LOCAL_FILES/target-selection.json}" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        payload = json.load(source)
    check = payload.get("check", {}) if isinstance(payload, dict) else {}
    raise SystemExit(0 if isinstance(check, dict) and bool(check) else 1)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
PY
    return $?
  fi
  return 1
}

STATUS_MODEL_MARK_ZERO_TARGETS() {
  : > "$CHECK_ZERO_TARGET_FILE" 2>/dev/null || true
  CHECK_FAILURE=1
  mark_check_hard_failure
}

STATUS_MODEL_WRITE_RUN_META() {
  [[ "${STATUS_MODEL_PARTIAL:-false}" == true || -e "$CHECK_ZERO_TARGET_FILE" ]] || return 0
  python3 - "${STATUS_MODEL_RECORD_FILE:-}" "$CHECK_RUN_META_FILE" <<'PY'
import base64
import json
import sys

record_file, meta_file = sys.argv[1:]
checked = 0
available = 0
known = True
try:
    records = open(record_file, encoding="utf-8")
except OSError:
    records = []
for line in records:
    fields = line.rstrip("\n").split("\t")
    if len(fields) < 7:
        continue
    try:
        value = base64.b64decode(fields[6]).decode()
    except (ValueError, UnicodeError):
        continue
    checked += 1
    if value in ("", "null"):
        known = False
    else:
        try:
            available += int(value)
        except ValueError:
            known = False
if records:
    records.close()
with open(meta_file, "w", encoding="utf-8") as output:
    json.dump({"checked": checked, "available": available if known else None}, output)
PY
}

# Central remote phases are diagnostic data. Keep them in the structured
# diagnostics artifact and only expose them in the normal log in DEBUG mode.
# User-facing failures are reported separately with their concrete cause.
CENTRAL_REMOTE_PHASE() {
  local message="$*"
  STATUS_MODEL_DIAGNOSTIC "$message"
  if [[ "${DEBUG:-false}" == true && -z "${STATUS_MODEL_DIAGNOSTICS_FILE:-}" ]]; then
    printf '%s\n' "$message" >&2
  fi
}

# Explicitly opt-in trace for one controlled remote-check run. This records
# lifecycle metadata only and does not alter execution, retries, or results.
REMOTE_TRACE() {
  [[ "${UU_REMOTE_TRACE:-false}" == true ]] || return 0
  STATUS_MODEL_DIAGNOSTIC "REMOTE_TRACE $*"
  [[ -n "${STATUS_MODEL_DIAGNOSTICS_FILE:-}" ]] || printf 'REMOTE_TRACE %s\n' "$*" >&2
}

# The individual remote-target check keeps machine-readable status on stdout
# and writes bounded execution phases to a separate diagnostics sidecar.
# Values passed here are deliberately limited to stable tokens and numeric
# return codes; never copy command output, credentials, or package URLs.
CHECK_REMOTE_TARGET_PHASE() {
  [[ "${UU_REMOTE_TARGET_CHECK_DIAGNOSTICS:-false}" == true ]] || return 0
  local phase="${1:-unknown}" detail="${2:-}" target="${VM:-unknown}"
  [[ "$phase" =~ ^[a-z0-9_]+$ ]] || phase=invalid
  [[ "$target" =~ ^[0-9]{1,9}$ ]] || target=unknown
  [[ -z "$detail" || ( ${#detail} -le 192 && "$detail" =~ ^[A-Za-z0-9_.=:-]+([[:space:]]+[A-Za-z0-9_.=:-]+)*$ ) ]] || detail=invalid
  STATUS_MODEL_DIAGNOSTIC "REMOTE_TARGET_CHECK_PHASE target=$target phase=$phase${detail:+ }$detail"
}

# Tag filter
TAG_FILTER_FILE="${TAG_FILTER_FILE:-$LOCAL_FILES/tag-filter.sh}"
USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
# shellcheck disable=SC1090,SC1091
. "$TAG_FILTER_FILE"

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

SANITIZE_NUMBER() {
  echo "$1" | tr -cd '0-9'
}

# Keep check output aligned with the canonical status fields.  A package
# manager may provide a total or normal count without a reliable security
# classification; never render that missing value as an empty half-line.
PRINT_UPDATE_SPLIT() {
  local normal="${1:-Unknown}" security="${2:-Unknown}"
  [[ -n "$normal" && "$normal" != null ]] || normal=Unknown
  [[ -n "$security" && "$security" != null ]] || security=Unknown
  printf 'Normal updates: %s\n' "$normal"
  printf 'Security updates: %s\n' "$security"
}

PRINT_UPDATE_TOTAL() {
  local total="${1:-Unknown}"
  [[ -n "$total" && "$total" != null ]] || total=Unknown
  printf 'Updates: %s\n' "$total"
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
    QEMU_EXEC_ERROR_CLASS=QGA_GUEST_EXEC
  }
  QEMU_GUEST_EXEC_READONLY() { QEMU_GUEST_EXEC "$@"; }
fi

ARGUMENTS () {
  local check_rc
  while [[ $# -gt 0 ]]; do
    local ARGUMENT="$1"
    case "$ARGUMENT" in
      -c) RICM=true ;;
      -u) RDU=true ;;
      chost)
        COMMAND=true
        STATUS_MODEL_PARTIAL=true
        OUTPUT_TO_FILE
        CHECK_HOST_ITSELF || CHECK_FAILURE=1
        ;;
      node-host)
        # Dedicated explicit node-check entry point. This path cannot
        # expand into guest checks, regardless of update.conf guest flags.
        COMMAND=true
        STATUS_MODEL_PARTIAL=true
        OUTPUT_TO_FILE
        if ! declare -f API_CHECK_NODE_IDENTITY_GUARD >/dev/null 2>&1 ||
          API_CHECK_NODE_IDENTITY_GUARD; then
          CHECK_HOST_ITSELF || CHECK_FAILURE=1
        else
          printf 'API_TARGET_IDENTITY_MISMATCH: node identity changed before check execution.\n' >&2
          CHECK_FAILURE=1
        fi
        ;;
      ccontainer)
        COMMAND=true
        STATUS_MODEL_PARTIAL=true
        OUTPUT_TO_FILE
        if [[ -n "${2:-}" ]]; then
          if CHECK_SINGLE_CONTAINER "$2"; then check_rc=0; else check_rc=$?; fi
          shift
        else
          if CHECK_SINGLE_CONTAINER "$CONTAINER"; then check_rc=0; else check_rc=$?; fi
        fi
        [[ "$check_rc" -eq 0 ]] || CHECK_FAILURE=1
        ;;
      cvm)
        COMMAND=true
        STATUS_MODEL_PARTIAL=true
        OUTPUT_TO_FILE
        if [[ -n "${2:-}" ]]; then
          if declare -f CHECK_VM_LIFECYCLE >/dev/null 2>&1; then
            if CHECK_VM_LIFECYCLE "$2"; then check_rc=0; else check_rc=$?; fi
          elif CHECK_VM "$2"; then
            check_rc=0
          else
            check_rc=$?
          fi
          shift
        else
          if declare -f CHECK_VM_LIFECYCLE >/dev/null 2>&1; then
            if CHECK_VM_LIFECYCLE "$VM"; then check_rc=0; else check_rc=$?; fi
          elif CHECK_VM; then
            check_rc=0
          else
            check_rc=$?
          fi
        fi
        [[ "$check_rc" -eq 0 ]] || CHECK_FAILURE=1
        ;;
      host)
        COMMAND=true
        OUTPUT_TO_FILE
        if [[ "$WITH_HOST" == true && "${UU_INTERNAL_SKIP_HOST_TARGET:-false}" != true ]]; then CHECK_HOST_ITSELF; fi
        # An explicit node check is a host observation, even when the
        # global configuration enables guest checks.  The configured guest
        # scope belongs to the full/automatic check path only.
        if [[ "${UU_CHECK_SCOPE:-}" != host && "$WITH_LXC" == true ]]; then CONTAINER_CHECK_START; fi
        if [[ "${UU_CHECK_SCOPE:-}" != host && "$WITH_VM" == true ]]; then VM_CHECK_START; fi
        ;;
      cluster)
        COMMAND=true
        OUTPUT_TO_FILE
        HOST_CHECK_START
        ;;
      *)
        echo -e "\n${RD}  Error: Got an unexpected argument \"$ARGUMENT\"${CL}";
        USAGE;
        exit 2;
        ;;
    esac
    shift
  done
}

# Usage
USAGE () {
  echo -e "\nUsage: $0 {COMMAND}\n"
  echo -e "{COMMAND}:"
  echo -e "========="
  echo -e "  host                 Host-Mode"
  echo -e "  cluster              Cluster-Mode\n"
  echo -e "Report issues at: <https://github.com/BassT23/Proxmox/issues>\n"
}


READ_WRITE_CONFIG () {
  SSH_PORT=$(awk -F'"' '/^SSH_PORT=/ {print $2}' $CONFIG_FILE)
  INCLUDE_PHASED_UPDATES=$(awk -F'"' '/^INCLUDE_PHASED_UPDATES=/ {print $2}' "$CONFIG_FILE")
  EMAIL_USER=$(awk -F'"' '/^EMAIL_USER=/ {print $2}' $CONFIG_FILE)
  EMAIL_SENDER=$(awk -F'"' '/^EMAIL_SENDER=/ {print $2}' $CONFIG_FILE)
  EMAIL_DAILY_CHECK=$(awk -F'"' '/^EMAIL_DAILY_CHECK=/ {print $2}' $CONFIG_FILE)
  EMAIL_NO_UPDATES=$(awk -F'"' '/^EMAIL_NO_UPDATES=/ {print $2}' $CONFIG_FILE)
  EMAIL_ONLY_SECURITY=$(awk -F'"' '/^EMAIL_ONLY_SECURITY=/ {print $2}' $CONFIG_FILE)
  EMAIL_USER="${EMAIL_USER:-root}"
  EMAIL_SENDER="${EMAIL_SENDER:-$USER}"
  if declare -f STATUS_MODEL_EXPAND_SENDER >/dev/null 2>&1; then
    EMAIL_SENDER=$(STATUS_MODEL_EXPAND_SENDER "$EMAIL_SENDER")
  fi
  EMAIL_DAILY_CHECK="${EMAIL_DAILY_CHECK:-true}"
  EMAIL_NO_UPDATES="${EMAIL_NO_UPDATES:-false}"
  EMAIL_ONLY_SECURITY="${EMAIL_ONLY_SECURITY:-false}"
  WITH_HOST=$(awk -F'"' '/^CHECK_WITH_HOST=/ {print $2}' $CONFIG_FILE)
  WITH_LXC=$(awk -F'"' '/^CHECK_WITH_LXC=/ {print $2}' $CONFIG_FILE)
  WITH_VM=$(awk -F'"' '/^CHECK_WITH_VM=/ {print $2}' $CONFIG_FILE)
  RUNNING=$(awk -F'"' '/^CHECK_RUNNING_CONTAINER=/ {print $2}' $CONFIG_FILE)
  STOPPED=$(awk -F'"' '/^CHECK_STOPPED_CONTAINER=/ {print $2}' $CONFIG_FILE)
  RUNNING_VM=$(awk -F'"' '/^CHECK_RUNNING_VM=/ {print $2}' $CONFIG_FILE)
  STOPPED_VM=$(awk -F'"' '/^CHECK_STOPPED_VM=/ {print $2}' $CONFIG_FILE)
  PAUSED_VM=$(awk -F'"' '/^CHECK_PAUSED_VM=/ {print $2}' $CONFIG_FILE)
  # REBOOT_IF_NEEDED belongs to update.sh; checks only report reboot_required.
  EXCLUDED=$(awk -F'"' '/^EXCLUDE_UPDATE_CHECK=/ {print $2}' $CONFIG_FILE)
  ONLY=$(awk -F'"' '/^ONLY_UPDATE_CHECK=/ {print $2}' $CONFIG_FILE)
  USE_INTERNAL_TARGET_SELECTION=$(awk -F'"' '/^USE_INTERNAL_TARGET_SELECTION=/ {print $2}' "$CONFIG_FILE")
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  CHECK_URL=$(awk -F '"' '/^URL_FOR_INTERNET_CHECK=/ {print $2}' $CONFIG_FILE)
  EXE_FOR_INTERNET_CHECK=$(awk -F '"' '/^EXE_FOR_INTERNET_CHECK=/ {print $2}' $CONFIG_FILE)
  EXE_FOR_INTERNET_CHECK="${EXE_FOR_INTERNET_CHECK:-ping}"
  LXC_START_DELAY=$(awk -F'"' '/^LXC_START_DELAY=/ {print $2}' "$CONFIG_FILE")
  LXC_START_DELAY=$(SANITIZE_NUMBER "$LXC_START_DELAY")
  LXC_START_DELAY="${LXC_START_DELAY:-5}"
  VM_START_DELAY=$(awk -F'"' '/^VM_START_DELAY=/ {print $2}' "$CONFIG_FILE")
  VM_START_DELAY=$(SANITIZE_NUMBER "$VM_START_DELAY")
  VM_START_DELAY="${VM_START_DELAY:-45}"

  if declare -f apply_only_exclude_tags >/dev/null 2>&1; then
    export UU_FILTER_SCOPE=check
    apply_only_exclude_tags ONLY EXCLUDED
  fi
}

INITIALIZE_CHECK_RUNTIME_PATHS() {
  local runtime_base
  if [[ -z "$JOB_RUNTIME_WORK_DIR" && -z "${UU_TEMP_STATE_DIR+x}" &&
    "${UU_JOB_RUNTIME_ACTIVE:-false}" != true ]]; then
    runtime_base="$LOCAL_FILES/temp"
    mkdir -p -- "$runtime_base" || return 1
    JOB_RUNTIME_WORK_DIR=$(mktemp -d -- "$runtime_base/check.XXXXXX") || return 1
    CHECK_RUNTIME_OWNED=true
  fi
  if [[ -n "$JOB_RUNTIME_WORK_DIR" ]]; then
    TEMP_STATE_DIR="${UU_TEMP_STATE_DIR:-$JOB_RUNTIME_WORK_DIR/temp}"
    CHECK_TEMP_DIR="${UU_CHECK_TEMP_DIR:-$TEMP_STATE_DIR/check}"
    CHECK_OUTPUT_FILE="${UU_CHECK_OUTPUT_FILE:-$JOB_RUNTIME_WORK_DIR/check-output}"
    MAIL_OUTPUT_FILE="${UU_MAIL_OUTPUT_FILE:-$JOB_RUNTIME_WORK_DIR/mail-output}"
    UU_JOB_WORK_DIR="$JOB_RUNTIME_WORK_DIR"
    export UU_JOB_WORK_DIR
  else
    TEMP_STATE_DIR="${UU_TEMP_STATE_DIR:-$TEMP_STATE_DIR}"
    CHECK_TEMP_DIR="${UU_CHECK_TEMP_DIR:-$TEMP_STATE_DIR/check}"
    CHECK_OUTPUT_FILE="${UU_CHECK_OUTPUT_FILE:-$TEMP_STATE_DIR/check-output}"
    MAIL_OUTPUT_FILE="${UU_MAIL_OUTPUT_FILE:-$TEMP_STATE_DIR/mail-output}"
  fi
  if ! mkdir -p -- "$TEMP_STATE_DIR" "$CHECK_TEMP_DIR"; then
    if [[ "$CHECK_RUNTIME_OWNED" == true && -n "$JOB_RUNTIME_WORK_DIR" &&
      "$JOB_RUNTIME_WORK_DIR" == "$LOCAL_FILES"/temp/check.* && ! -L "$JOB_RUNTIME_WORK_DIR" ]]; then
      rm -rf -- "$JOB_RUNTIME_WORK_DIR" || true
    fi
    return 1
  fi
  UU_TEMP_STATE_DIR="$TEMP_STATE_DIR"
  UU_CHECK_TEMP_DIR="$CHECK_TEMP_DIR"
  UU_CHECK_OUTPUT_FILE="$CHECK_OUTPUT_FILE"
  UU_MAIL_OUTPUT_FILE="$MAIL_OUTPUT_FILE"
  export UU_TEMP_STATE_DIR UU_CHECK_TEMP_DIR UU_CHECK_OUTPUT_FILE UU_MAIL_OUTPUT_FILE
  export UU_JOB_RUNTIME_ACTIVE=true
}

PUBLISH_CHECK_OUTPUT() {
  local destination="$LOCAL_FILES/check-output" destination_dir temp_file metadata uid gid mode
  [[ -f "$CHECK_OUTPUT_FILE" ]] || return 0
  if [[ -L "$destination" ]]; then
    destination=$(readlink -e -- "$destination") || return 1
  fi
  destination_dir=$(dirname -- "$destination")
  [[ -d "$destination_dir" ]] || return 1
  temp_file=$(mktemp -- "$destination_dir/.check-output.uu.XXXXXX") || return 1
  if ! cp -- "$CHECK_OUTPUT_FILE" "$temp_file"; then
    rm -f -- "$temp_file"
    return 1
  fi
  if [[ -e "$destination" ]]; then
    metadata=$(stat -c '%u %g %a' -- "$destination") || { rm -f -- "$temp_file"; return 1; }
    read -r uid gid mode <<< "$metadata"
    if ! chown "$uid:$gid" "$temp_file" || ! chmod "$mode" "$temp_file"; then
      rm -f -- "$temp_file"
      return 1
    fi
  else
    chmod 0644 "$temp_file" || { rm -f -- "$temp_file"; return 1; }
  fi
  mv -f -- "$temp_file" "$destination" || { rm -f -- "$temp_file"; return 1; }
}

# Initial inventory must avoid invoking a package manager in a guest that has
# no network access.  Keep this preflight inside the guest transport and only
# use it for the read-only onboarding mode; normal checks retain their
# established semantics.
GUEST_INTERNET_PREFLIGHT_COMMAND() {
  local executable="${EXE_FOR_INTERNET_CHECK:-ping}" url="${CHECK_URL:-}"
  UU_CONNECTIVITY_PROBE_COMMAND "$executable" "$url" true
}

# shellcheck disable=SC2329  # invoked by GUEST_INTERNET_PREFLIGHT_RETRY
GUEST_INTERNET_PREFLIGHT_PCT() {
  local command output command_rc=0
  command=$(GUEST_INTERNET_PREFLIGHT_COMMAND) || return 1
  output=$(UU_CHECK_PCT_COMMAND_TIMEOUT="${UU_GUEST_PREFLIGHT_TIMEOUT:-5}" \
    RUN_PCT_COMMAND "$1" sh -c "$command" 2>&1) || command_rc=$?
  if [[ "$command_rc" -eq 0 ]]; then return 0; fi
  UU_CONNECTIVITY_CLASSIFY_FAILURE pct "$command_rc" "$output"
  return "$command_rc"
}

# shellcheck disable=SC2329  # invoked by GUEST_INTERNET_PREFLIGHT_RETRY
GUEST_INTERNET_PREFLIGHT_SSH() {
  local command output command_rc=0
  command=$(GUEST_INTERNET_PREFLIGHT_COMMAND) || return 1
  output=$(UU_CHECK_SSH_COMMAND_TIMEOUT="${UU_GUEST_PREFLIGHT_TIMEOUT:-5}" \
    RUN_SSH_COMMAND "$1" "$2" "$3" "$command" 2>&1) || command_rc=$?
  if [[ "$command_rc" -eq 0 ]]; then return 0; fi
  UU_CONNECTIVITY_CLASSIFY_FAILURE ssh "$command_rc" "$output"
  return "$command_rc"
}

# shellcheck disable=SC2329  # invoked by GUEST_INTERNET_PREFLIGHT_RETRY
GUEST_INTERNET_PREFLIGHT_QGA() {
  local command
  command=$(GUEST_INTERNET_PREFLIGHT_COMMAND) || return 1
  QEMU_GUEST_EXEC_READONLY "$1" --timeout "${UU_GUEST_PREFLIGHT_TIMEOUT:-5}" -- bash -c "$command"
  if [[ "$QEMU_EXEC_TRANSPORT_RC" -eq 0 && "$QEMU_EXEC_EXITCODE" -eq 0 ]]; then
    return 0
  fi
  local command_rc="${QEMU_EXEC_TRANSPORT_RC:-1}"
  [[ "$QEMU_EXEC_TRANSPORT_RC" -eq 0 ]] && command_rc="${QEMU_EXEC_EXITCODE:-1}"
  UU_CONNECTIVITY_CLASSIFY_FAILURE qga "$command_rc" \
    "${QEMU_EXEC_STDOUT:-}${QEMU_EXEC_STDERR:-}${QEMU_EXEC_OUTPUT:-}" "${QEMU_EXEC_ERROR_CLASS:-}"
  return "$command_rc"
}

# A guest can be reachable while its network namespace, DNS, or route is still
# settling.  Retry only the read-only connectivity probe, never the guest
# lifecycle or package-count command.  The attempt count and delay are shared
# with update.sh through target-runtime.sh.
GUEST_INTERNET_PREFLIGHT_RETRY() {
  local probe="${1:-}" command_rc=0
  shift || true
  [[ -n "$probe" ]] || return 1
  declare -F "$probe" >/dev/null 2>&1 || return 1
  declare -F GUEST_INTERNET_PREFLIGHT_COMMAND >/dev/null 2>&1 || return 1
  # Missing/invalid local connectivity configuration is not transient and
  # must not cause a second guest contact attempt.
  GUEST_INTERNET_PREFLIGHT_COMMAND >/dev/null || command_rc=$?
  if [[ "$command_rc" -ne 0 ]]; then
    if [[ "$command_rc" -eq 2 ]]; then
      UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CONFIGURATION_INVALID
      UU_CONNECTIVITY_ERROR_MESSAGE='The configured connectivity-check address is empty or invalid.'
    else
      UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CHECK_UNCLASSIFIED
      UU_CONNECTIVITY_ERROR_MESSAGE='The configured connectivity probe could not be prepared.'
    fi
    # shellcheck disable=SC2034 # consumed by GUEST_CONNECTIVITY_FAILURE
    UU_CONNECTIVITY_ERROR_RC="$command_rc"
    UU_CONNECTIVITY_REACHABLE=null
    return 1
  fi
  UU_RETRY_READONLY_PROBE "$probe" "$@"
}

# A host-only check may use the configured host connectivity probe.  Guest
# checks must not be gated by this host-side HTTP probe: each guest transport
# performs its own bounded, target-specific connectivity check where needed.
CHECK_GLOBAL_INTERNET_REQUIRED() {
  case "${1:-}" in
    chost|node-host) return 0 ;;
    *) return 1 ;;
  esac
}

CHECK_GLOBAL_INTERNET() {
  local timeout_seconds="${UU_GLOBAL_INTERNET_TIMEOUT:-10}"
  local executable="${EXE_FOR_INTERNET_CHECK:-ping}" command_rc=0
  [[ "$timeout_seconds" =~ ^[0-9]+$ && "$timeout_seconds" -gt 0 ]] || timeout_seconds=10
  CHECK_GLOBAL_INTERNET_ERROR_CODE=CONNECTIVITY_FAILED
  CHECK_GLOBAL_INTERNET_ERROR_RC=unknown
  CHECK_GLOBAL_INTERNET_ERROR_MESSAGE='The configured connectivity probe returned failure; this alone does not establish that DNS or general Internet access is unavailable.'
  if [[ -z "${CHECK_URL:-}" ]]; then
    CHECK_GLOBAL_INTERNET_ERROR_CODE=CONNECTIVITY_CONFIGURATION_INVALID
    CHECK_GLOBAL_INTERNET_ERROR_RC=2
    CHECK_GLOBAL_INTERNET_ERROR_MESSAGE='The configured connectivity-check address is empty.'
    return 2
  fi
  if ! command -v "$executable" >/dev/null 2>&1; then
    CHECK_GLOBAL_INTERNET_ERROR_CODE=CONNECTIVITY_PROBE_UNAVAILABLE
    CHECK_GLOBAL_INTERNET_ERROR_RC=127
    CHECK_GLOBAL_INTERNET_ERROR_MESSAGE='The configured connectivity probe program is not available on the host.'
    return 127
  fi
  if ! command -v timeout >/dev/null 2>&1; then
    CHECK_GLOBAL_INTERNET_ERROR_CODE=CONNECTIVITY_CHECK_UNCLASSIFIED
    CHECK_GLOBAL_INTERNET_ERROR_RC=127
    CHECK_GLOBAL_INTERNET_ERROR_MESSAGE='The timeout utility required to bound the host connectivity probe is unavailable.'
    return 127
  fi
  if timeout --kill-after=2s "$timeout_seconds" "$executable" -q -c1 \
    "$CHECK_URL" >/dev/null 2>&1; then
    return 0
  else
    command_rc=$?
  fi
  CHECK_GLOBAL_INTERNET_ERROR_RC="$command_rc"
  if [[ "$command_rc" -eq 124 ]]; then
    CHECK_GLOBAL_INTERNET_ERROR_CODE=CONNECTIVITY_CHECK_TIMEOUT
    CHECK_GLOBAL_INTERNET_ERROR_MESSAGE='The configured host connectivity probe timed out; its result is unknown.'
  fi
  return "$command_rc"
}

# Wait for bootup / reboot
# Container
WAIT_FOR_BOOTUP_LXC () {
  MAX_RETRIES=10
  COUNT=1
  sleep "$LXC_START_DELAY"
  while [ $COUNT -le $MAX_RETRIES ]; do
    if timeout 10 pct exec "$CONTAINER" -- sh -c "exit" >/dev/null 2>&1; then
      break
    else
      sleep "$LXC_START_DELAY"
    fi
    COUNT=$((COUNT+1))
  done
  if [ $COUNT -gt $MAX_RETRIES ]; then
    return 1
  fi
}

WAIT_FOR_QGA () {
  local max_wait=300 interval=5 probe_timeout=3 started_at now elapsed remaining
  started_at=$(date +%s)
  if [[ "${DEBUG:-false}" == true ]]; then
    echo -e "${OR}⏳ Waiting for QEMU Guest Agent on VM $VM${CL}"
  fi
  while :; do
    if timeout "$probe_timeout" qm agent "$VM" ping >/dev/null 2>&1; then
      now=$(date +%s)
      elapsed=$((now - started_at))
      if [[ "${DEBUG:-false}" == true ]]; then
        echo -e "${GR}✅ QEMU Guest Agent ready after ${elapsed} seconds${CL}"
      fi
      return 0
    fi
    now=$(date +%s)
    elapsed=$((now - started_at))
    if [[ "${DEBUG:-false}" == true ]]; then
      echo "QGA readiness probe failed for VM $VM after ${elapsed} seconds"
    fi
    (( elapsed >= max_wait )) && break
    remaining=$((max_wait - elapsed))
    sleep "$(( remaining < interval ? remaining : interval ))"
  done
  echo -e "${RD}❌ QEMU Guest Agent did not become ready within ${max_wait} seconds${CL}"
  return 1
}

## HOST ##
# Resolve a cluster member's stable node name before attempting SSH.  HOSTS is
# intentionally kept as the corosync ring address list for the existing
# transport path, but status identity must not change when a node is offline.
CLUSTER_HOST_NODE () {
  local host="$1"
  if declare -f cluster_target_node_for_host >/dev/null 2>&1; then
    cluster_target_node_for_host "$host"
    return $?
  fi
  [[ -f /etc/pve/corosync.conf ]] || return 5
  awk -v address="$host" '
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
    END {
      if (matches == 1) print result
      else exit 1
    }
  ' /etc/pve/corosync.conf
}

# Host Check Start
HOST_IS_LOCAL () {
  local candidate="$1"
  if declare -f cluster_target_node_is_local >/dev/null 2>&1; then
    cluster_target_node_is_local "$candidate"
    return $?
  fi
  local local_node
  local_node=$(hostname -s 2>/dev/null || hostname) || return 2
  [[ -n "$local_node" ]] || return 2
  [[ "${candidate,,}" == "${local_node,,}" ]]
}

# Bound only the remote setup/transfer operations used while preparing a
# cluster host check.  ConnectTimeout limits TCP connection establishment, but
# it does not stop an SSH/SCP command that connected and then stopped
# responding (for example an offline cluster fixture with a stale route).
CHECK_REMOTE_SSH () {
  timeout "${UU_CHECK_SSH_COMMAND_TIMEOUT:-15}" ssh "${INTERNAL_SSH_ARGS[@]}" "$@"
}

CHECK_REMOTE_SCP () {
  local scp_args=()
  if [[ -n "${INTERNAL_SSH_IDENTITY_FILE:-}" ]]; then scp_args=(-o BatchMode=yes -o ConnectTimeout=5 -o IdentitiesOnly=yes -i "$INTERNAL_SSH_IDENTITY_FILE"); fi
  timeout "${UU_CHECK_SSH_COMMAND_TIMEOUT:-15}" scp "${scp_args[@]}" "$@"
}

# A remote check contains the complete read-only host/guest inspection.  The
# timeout for that inspection is applied inside the remote wrapper.  The SSH
# session itself gets a separate, slightly longer wrapper budget so the
# status-model finalization and completion marker can still run after an
# inner timeout.
CHECK_REMOTE_JOB_SSH () {
  local job_timeout="${UU_CHECK_REMOTE_JOB_TIMEOUT:-300}"
  local wrapper_timeout="${UU_CHECK_REMOTE_WRAPPER_TIMEOUT:-$((job_timeout + 60))}"
  timeout "$wrapper_timeout" ssh "${INTERNAL_SSH_ARGS[@]}" "$@"
}

# Stage only the VM SSH context belonging to one remote cluster node.  Global
# checks run from a streamed check script, so relying on the worker's
# persistent /etc/ultimate-updater/VMs or internal-ssh.conf silently loses
# controller-side SSH configuration.  Every failure is recorded for the
# affected VM(s) before the remote check is allowed to start.
CHECK_HOST_STAGE_VM_SSH_CONTEXT() {
  local node="$1" host="$2" port="$3" remote_dir="$4"
  local inventory vm_id vm_name profile filtered_config stage_message
  local index failure_index need_profiles=false
  local -a vm_ids=() vm_names=()
  inventory=$(cluster_target_vm_inventory_for_node "$node") || {
    STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error \
      REMOTE_VM_INVENTORY_UNAVAILABLE "Could not determine virtual machines owned by node $node for the remote check" "$node" "$node"
    return 1
  }
  while IFS=$'\t' read -r vm_id vm_name; do
    [[ -n "$vm_id" ]] || continue
    vm_ids+=("$vm_id")
    vm_names+=("${vm_name:-$vm_id}")
  done <<< "$inventory"
  stage_message="Could not stage VM SSH context for node $node"
  filtered_config=$(mktemp) || {
    STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
    return 1
  }
  if ! cluster_target_stageable_helper "$INTERNAL_SSH_FILE" ||
    ! cluster_target_write_vm_ssh_config "${INTERNAL_SSH_CONFIG_FILE:-$LOCAL_FILES/internal-ssh.conf}" \
      "$filtered_config" "${vm_ids[@]}"; then
    rm -f -- "$filtered_config"
    STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
    for index in "${!vm_ids[@]}"; do
      STATUS_MODEL_RECORD "${vm_ids[$index]}" vm ssh false "" "" "null" "null" error VM_SSH_STAGING_FAILED \
        "$stage_message for VM ${vm_ids[$index]}" "$node" "${vm_names[$index]}"
    done
    return 1
  fi
  if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$port" \
      "$INTERNAL_SSH_FILE" "$host:$remote_dir/internal-ssh.sh" >/dev/null 2>&1 ||
    ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$port" \
      "$filtered_config" "$host:$remote_dir/internal-ssh.conf" >/dev/null 2>&1; then
    rm -f -- "$filtered_config"
    STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
    for index in "${!vm_ids[@]}"; do
      STATUS_MODEL_RECORD "${vm_ids[$index]}" vm ssh false "" "" "null" "null" error VM_SSH_STAGING_FAILED \
        "$stage_message for VM ${vm_ids[$index]}" "$node" "${vm_names[$index]}"
    done
    return 1
  fi
  for index in "${!vm_ids[@]}"; do
    vm_id="${vm_ids[$index]}"
    profile="$LOCAL_FILES/VMs/$vm_id"
    [[ -e "$profile" || -L "$profile" ]] || continue
    if ! cluster_target_secure_stage_file "$profile"; then
      rm -f -- "$filtered_config"
      STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
      for failure_index in "${!vm_ids[@]}"; do
        STATUS_MODEL_RECORD "${vm_ids[$failure_index]}" vm ssh false "" "" "null" "null" error VM_SSH_STAGING_FAILED \
          "$stage_message for VM ${vm_ids[$failure_index]}" "$node" "${vm_names[$failure_index]}"
      done
      return 1
    fi
    need_profiles=true
  done
  if [[ "$need_profiles" == true ]] &&
    ! CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$host" -p "$port" \
      "mkdir -p -- '$remote_dir/VMs'" >/dev/null 2>&1; then
    rm -f -- "$filtered_config"
    STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
    return 1
  fi
  for index in "${!vm_ids[@]}"; do
    vm_id="${vm_ids[$index]}"
    profile="$LOCAL_FILES/VMs/$vm_id"
    [[ -e "$profile" || -L "$profile" ]] || continue
    if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$port" \
        "$profile" "$host:$remote_dir/VMs/$vm_id" >/dev/null 2>&1; then
      rm -f -- "$filtered_config"
      STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
    for failure_index in "${!vm_ids[@]}"; do
      STATUS_MODEL_RECORD "${vm_ids[$failure_index]}" vm ssh false "" "" "null" "null" error VM_SSH_STAGING_FAILED \
        "$stage_message for VM ${vm_ids[$failure_index]}" "$node" "${vm_names[$failure_index]}"
      done
      return 1
    fi
  done
  rm -f -- "$filtered_config"
  CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$host" -p "$port" \
    "chmod 600 '$remote_dir/internal-ssh.sh' '$remote_dir/internal-ssh.conf'" >/dev/null 2>&1 || {
      STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
      return 1
    }
  for index in "${!vm_ids[@]}"; do
    vm_id="${vm_ids[$index]}"
    profile="$LOCAL_FILES/VMs/$vm_id"
    [[ -e "$profile" || -L "$profile" ]] || continue
    CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$host" -p "$port" \
      "chmod 600 '$remote_dir/VMs/$vm_id'" >/dev/null 2>&1 || {
        STATUS_MODEL_RECORD "host:$node" host ssh true "" "" "null" "null" error REMOTE_VM_SSH_STAGING_FAILED "$stage_message" "$node" "$node"
        for failure_index in "${!vm_ids[@]}"; do
          STATUS_MODEL_RECORD "${vm_ids[$failure_index]}" vm ssh false "" "" "null" "null" error VM_SSH_STAGING_FAILED \
            "$stage_message for VM ${vm_ids[$failure_index]}" "$node" "${vm_names[$failure_index]}"
        done
        return 1
      }
  done
  return 0
}

# Keep remote artifact diagnostics in the job log without exposing command
# output, credentials, or SSH material.  Normal successful runs stay quiet;
# DEBUG or a retrieval failure includes the complete correlation data.
REMOTE_STATUS_DIAGNOSTICS () {
  local level="$1" node="$2" host="$3" run_dir="$4" done_file="$5" status_path="$6"
  local done_found="$7" done_value="$8" status_found="$9" status_size="${10}"
  local completion_transport_rc="${11}" status_transport_rc="${12}" json_result="${13}" cleanup_state="${14}" classification="${15}"
  local diagnostic_found="${16}" diagnostic_size="${17}" diagnostic_transport_rc="${18}"
  # Retrieval/correlation details are internal diagnostics.  A failed target
  # is reported separately by REMOTE_STATUS_FAILURE_SUMMARY; do not expose
  # transport and artifact metadata in the normal user log.
  [[ "${DEBUG:-false}" == true ]] || return 0
  printf 'Remote status diagnostics: node=%s host=%s run=%s remote_dir=%s completion=%s completion_found=%s remote_rc=%s status_file=%s status_found=%s status_size=%s completion_transport_rc=%s status_transport_rc=%s json=%s classification=%s diagnostic_found=%s diagnostic_size=%s diagnostic_transport_rc=%s cleanup=%s\n' \
    "$node" "$host" "$(basename -- "$run_dir")" "$run_dir" "$done_file" \
    "$done_found" "${done_value:-unknown}" "$status_path" "$status_found" \
    "$status_size" "$completion_transport_rc" "$status_transport_rc" "$json_result" "$classification" \
    "$diagnostic_found" "$diagnostic_size" "$diagnostic_transport_rc" "$cleanup_state"
}

# A remote status file can be valid and still describe a failed target.  Keep
# the remote RC authoritative, but surface those target-level errors in the
# central log instead of leaving the operator with only "remote rc=1".
REMOTE_STATUS_FAILURE_SUMMARY () {
  local status_file="$1" node="$2"
  [[ "${DEBUG:-false}" == true ]] || return 0
  [[ -s "$status_file" ]] || return 0
  python3 - "$status_file" "$node" <<'PY' 2>/dev/null || true
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(0)

for target in payload.get("targets", []):
    error = target.get("error")
    if not isinstance(error, dict):
        continue
    target_id = target.get("id", "unknown")
    target_name = target.get("name") or target_id
    code = error.get("code") or "CHECK_FAILED"
    message = error.get("message") or "remote target check failed"
    print(f"Remote check target {target_id} ({target_name}) failed: {code} - {message}")
PY
}

HOST_CHECK_START () {
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  local host_selected=true host_id host_node host_only_scope=false host_count=0 host_eligible_ids=""
  for host in $HOSTS; do host_count=$((host_count + 1)); done
  REMOTE_TRACE "step=host_candidates count=$host_count"
  for host in $HOSTS; do
    REMOTE_TRACE "step=host_candidate host=host:$(CLUSTER_HOST_NODE "$host")"
  done
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
    host_eligible_ids="$(for host in $HOSTS; do printf 'host:%s ' "$(CLUSTER_HOST_NODE "$host")"; done)"
    UU_FILTER_SCOPE=check UU_FILTER_ELIGIBLE_IDS="$host_eligible_ids" export UU_FILTER_SCOPE UU_FILTER_ELIGIBLE_IDS
  fi
  for HOST in $HOSTS; do
    host_selected=true
    host_only_scope=false
    host_node=$(CLUSTER_HOST_NODE "$HOST") || {
      CHECK_FAILURE=1
      echo -e "${RD:-}❌ Could not determine the canonical node identity for $HOST${CL:-}" >&2
      continue
    }
    host_id="host:$host_node"
    REMOTE_TRACE "host=$host_id step=host_loop_enter"
    if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
      # Guest checks below intentionally reuse UU_FILTER_ELIGIBLE_IDS for
      # their own scope. Keep host eligibility stable across those calls.
      TARGET_SELECTION_ALLOWS check "host:$(CLUSTER_HOST_NODE "$HOST")" "$host_eligible_ids" || host_selected=false
      if [[ "$host_selected" != true ]] &&
        ! TARGET_SELECTION_GUEST_ONLY_REQUIRES_HOST check "$host_id"; then
        continue
      fi
      if [[ "$host_selected" == true ]] &&
        TARGET_SELECTION_HAS_HOST_ONLY check &&
        ! TARGET_SELECTION_HAS_GUEST_ONLY check; then
        host_only_scope=true
      fi
    fi
    if HOST_IS_LOCAL "$host_node"; then
      REMOTE_TRACE "host=$host_id step=host_local_or_remote mode=local"
      [[ "$host_selected" == true ]] || export UU_INTERNAL_SKIP_HOST_TARGET=true
      [[ "$host_selected" == true ]] && CHECK_HOST_ITSELF
      if [[ "$host_only_scope" != true && "$WITH_LXC" == true ]]; then CONTAINER_CHECK_START; fi
      if [[ "$host_only_scope" != true && "$WITH_VM" == true ]]; then VM_CHECK_START; fi
      unset UU_INTERNAL_SKIP_HOST_TARGET
    else
      local host_local_rc=$?
      if [[ "$host_local_rc" -eq 2 ]]; then
        CHECK_FAILURE=1
        echo -e "${RD:-}❌ Could not determine the local node identity; refusing remote host dispatch for $host_node${CL:-}" >&2
        continue
      fi
      REMOTE_TRACE "host=$host_id step=host_local_or_remote mode=remote"
      [[ "$host_selected" == true ]] || export UU_INTERNAL_SKIP_HOST_TARGET=true
      [[ "$host_only_scope" == true ]] && export UU_INTERNAL_SKIP_GUEST_TARGETS=true
      REMOTE_TRACE "host=$host_id step=check_host_call"
      if ! CHECK_HOST "$HOST"; then
        CHECK_FAILURE=1
      fi
      unset UU_INTERNAL_SKIP_HOST_TARGET
      unset UU_INTERNAL_SKIP_GUEST_TARGETS
    fi
  done
}

# Host Check
CHECK_HOST () {
  local HOST=$1 remote_check_dir remote_status remote_status_file remote_done_file
  local remote_apt_count remote_apt_count_shell remote_rpm_count remote_cluster_target
  local remote_done_value remote_status_attempt HOST_NODE HOST_ID remote_done_error_file remote_status_error_file remote_diagnostics_error_file
  local remote_diagnostics_file remote_diagnostics_local_file remote_diagnostics_attempt
  local remote_check_setup
  local remote_done_found=false remote_done_transport_rc=0 remote_status_transport_rc=0
  local remote_diagnostics_found=false remote_diagnostics_size=0 remote_diagnostics_transport_rc=0
  local remote_status_found=false remote_status_size=0 remote_json_result=not-checked
  local remote_node_status_ok=false
  local remote_job_timeout="${UU_CHECK_REMOTE_JOB_TIMEOUT:-300}"
  local remote_cleanup_state=pending remote_diag_level=success remote_failure_class=none
  local remote_guest_helper_env=""
  local controller_commit=unknown provenance_env
  HOST_NODE=$(CLUSTER_HOST_NODE "$HOST")
  REMOTE_TRACE "host=host:$HOST_NODE step=check_host_enter"
  CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_START node=$HOST_NODE host=$HOST"
  if ! INTERNAL_SSH_RESOLVE_NODE "$HOST_NODE" "$HOST" "$SSH_PORT"; then
    CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=resolve"
    return 1
  fi
  if [[ "${INTERNAL_SSH_ENABLED:-true}" != true ]]; then
    CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=disabled"
    return 1
  fi
  HOST="${INTERNAL_SSH_HOST:-$HOST}"; SSH_PORT="${INTERNAL_SSH_PORT:-$SSH_PORT}"
  INTERNAL_SSH_USE_IDENTITY
  HOST_ID="host:$HOST_NODE"
  # The central shell PID alone is not a sufficient remote-job identity when
  # checks overlap or are retried.  Keep the artifact private to this one
  # dispatch and let the remote wrapper signal completion explicitly.
  remote_check_dir="/tmp/ultimate-updater-check-${$}-${RANDOM}-${RANDOM}"
  remote_apt_count="$remote_check_dir/apt-count.py"
  remote_apt_count_shell="$remote_check_dir/apt-count.sh"
  remote_rpm_count="$remote_check_dir/rpm-count.py"
  remote_cluster_target="$remote_check_dir/cluster-target.sh"
  remote_done_file="$remote_check_dir/completed"
  remote_runtime_env=""
  remote_status_env=""
  [[ "${UU_INTERNAL_SKIP_HOST_TARGET:-false}" == true ]] && remote_status_env=" UU_INTERNAL_SKIP_HOST_TARGET=true"
  remote_status_validation=""
  remote_status_file="$TEMP_STATE_DIR/remote-status-${BASHPID:-$$}-${RANDOM}.json"
  remote_diagnostics_file="$remote_check_dir/status-diagnostics"
  remote_diagnostics_local_file="$TEMP_STATE_DIR/remote-diagnostics-${BASHPID:-$$}-${RANDOM}.log"
  remote_done_error_file="${remote_status_file}.completion.err"
  remote_status_error_file="${remote_status_file}.status.err"
  remote_diagnostics_error_file="${remote_status_file}.diagnostics.err"
  printf -v remote_check_setup 'umask 077; mkdir -- %q' "$remote_check_dir"
  if ! CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "$remote_check_setup"; then
    echo -e "${RD}Could not create a private check workspace on remote host $HOST${CL}"
    CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=prepare-workspace"
    return 1
  fi
  if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "$LOCAL_FILES/update.conf" "$HOST:$remote_check_dir/update.conf" >/dev/null 2>&1 ||
    ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "$TAG_FILTER_FILE" "$HOST:$remote_check_dir/tag-filter.sh" >/dev/null 2>&1; then
    CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
    echo -e "${RD}Could not prepare matching check helper on remote host $HOST${CL}"
    STATUS_MODEL_RECORD "$HOST_ID" host ssh false "" "" "null" "null" offline SSH_UNREACHABLE "Could not prepare remote check" "$HOST_NODE"
    CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=prepare"
    return 1
  fi
  if [[ "${USE_INTERNAL_TARGET_SELECTION:-false}" == true && -f "${TARGET_SELECTION_SCRIPT:-}" ]]; then
    if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "$TARGET_SELECTION_SCRIPT" "$HOST:$remote_check_dir/target-selection.sh" >/dev/null 2>&1; then
      CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
      echo -e "${RD}Could not prepare remote target selection helper on host $HOST${CL}"
      return 1
    fi
    if [[ -f "${UU_TARGET_SELECTION_FILE:-$LOCAL_FILES/target-selection.json}" ]] &&
      ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "${UU_TARGET_SELECTION_FILE:-$LOCAL_FILES/target-selection.json}" "$HOST:$remote_check_dir/target-selection.json" >/dev/null 2>&1; then
      CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
      echo -e "${RD}Could not prepare remote target selection state on host $HOST${CL}"
      return 1
    fi
    remote_status_env=" UU_TARGET_SELECTION_SCRIPT='$remote_check_dir/target-selection.sh' UU_TARGET_SELECTION_FILE='$remote_check_dir/target-selection.json'$remote_status_env"
  fi
  REMOTE_TRACE "host=host:$HOST_NODE step=helper_prepare rc=0"
  if [[ -f "$TARGET_RUNTIME_FILE" ]]; then
    if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "$TARGET_RUNTIME_FILE" "$HOST:$remote_check_dir/target-runtime.sh" >/dev/null 2>&1; then
      CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
      echo -e "${RD}Could not prepare target runtime helper on remote host $HOST${CL}"
      STATUS_MODEL_RECORD "$HOST_ID" host ssh false "" "" "null" "null" offline SSH_UNREACHABLE "Could not prepare remote target runtime" "$HOST_NODE"
      CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=prepare-target-runtime"
      return 1
    fi
    if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" \
      "$LOCAL_FILES/apt-count.py" "$HOST:$remote_apt_count" >/dev/null 2>&1 ||
      ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" \
      "$LOCAL_FILES/apt-count.sh" "$HOST:$remote_apt_count_shell" >/dev/null 2>&1 ||
      ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" \
      "$LOCAL_FILES/rpm-count.py" "$HOST:$remote_rpm_count" >/dev/null 2>&1; then
      CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
      echo -e "${RD}Could not prepare package count helpers on remote host $HOST${CL}"
      return 1
    fi
    remote_runtime_env=" TARGET_RUNTIME_FILE='$remote_check_dir/target-runtime.sh' APT_COUNT_SCRIPT='$remote_apt_count' APT_COUNT_SHELL_SCRIPT='$remote_apt_count_shell' RPM_COUNT_SCRIPT='$remote_rpm_count'"
  fi
  remote_status_env=" LOCAL_FILES='$remote_check_dir' CONFIG_FILE='$remote_check_dir/update.conf' CLUSTER_TARGET_FILE='$remote_cluster_target' TAG_OUTPUT=false"
  if [[ -f "$STATUS_MODEL_SCRIPT" ]]; then
    if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "$STATUS_MODEL_SCRIPT" "$HOST:$remote_check_dir/status-model.sh" >/dev/null 2>&1; then
      CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
      echo -e "${RD}Could not prepare matching status helper on remote host $HOST${CL}"
      STATUS_MODEL_RECORD "$HOST_ID" host ssh false "" "" "null" "null" offline SSH_UNREACHABLE "Could not prepare remote status helper" "$HOST_NODE"
      CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=prepare-status-helper"
      return 1
    fi
    # Remote workers contribute records to the central summary.  Their local
    # filter banner is an execution detail and must not be repeated once per
    # worker in the user's job output.
    remote_status_env+=" STATUS_MODEL_NODE='$HOST_NODE' STATUS_MODEL_SCRIPT='$remote_check_dir/status-model.sh' STATUS_MODEL_FILE='$remote_check_dir/status.json' STATUS_MODEL_RECORD_FILE='$remote_check_dir/status.records' STATUS_MODEL_DIAGNOSTICS_FILE='$remote_diagnostics_file'"
    if [[ "${USE_INTERNAL_TARGET_SELECTION:-false}" == true && -f "${TARGET_SELECTION_SCRIPT:-}" ]]; then
      remote_status_env=" UU_TARGET_SELECTION_SCRIPT='$remote_check_dir/target-selection.sh' UU_TARGET_SELECTION_FILE='$remote_check_dir/target-selection.json'$remote_status_env"
    fi
    [[ "${UU_INTERNAL_SKIP_HOST_TARGET:-false}" == true ]] && remote_status_env=" UU_INTERNAL_SKIP_HOST_TARGET=true$remote_status_env"
    [[ "${UU_INTERNAL_SKIP_GUEST_TARGETS:-false}" == true ]] && remote_status_env=" UU_CHECK_SCOPE=host$remote_status_env"
    remote_status_validation=" if [[ \"\$remote_rc\" -eq 0 && ! -s '$remote_check_dir/status.json' ]]; then remote_rc=86; elif [[ \"\$remote_rc\" -eq 0 ]] && ! python3 -c 'import json,sys; payload=json.load(open(sys.argv[1], encoding=\"utf-8\")); assert isinstance(payload, dict) and isinstance(payload.get(\"targets\"), list)' '$remote_check_dir/status.json'; then remote_rc=87; fi;"
  fi
  if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" \
      "$CLUSTER_TARGET_FILE" "$HOST:$remote_cluster_target" >/dev/null 2>&1; then
    CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
    STATUS_MODEL_RECORD "$HOST_ID" host ssh true "" "" "null" "null" error REMOTE_HELPER_TRANSFER_FAILED \
      "Could not transfer cluster target helper to $HOST_NODE" "$HOST_NODE"
    CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=prepare-cluster-target"
    return 1
  fi
  if ! CHECK_HOST_STAGE_VM_SSH_CONTEXT "$HOST_NODE" "$HOST" "$SSH_PORT" "$remote_check_dir"; then
    CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
    CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=1 phase=prepare-vm-ssh"
    return 1
  fi
  remote_guest_helper_env=" INTERNAL_SSH_FILE='$remote_check_dir/internal-ssh.sh' INTERNAL_SSH_CONFIG_FILE='$remote_check_dir/internal-ssh.conf'"
  if [[ -r "$LOCAL_FILES/build-metadata" ]]; then
    controller_commit=$(awk -F'"' '$1 == "commit=" { print $2; exit }' "$LOCAL_FILES/build-metadata" 2>/dev/null || true)
    [[ "$controller_commit" =~ ^[0-9a-f]{40}$ ]] || controller_commit=unknown
    CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" \
      "$LOCAL_FILES/build-metadata" "$HOST:$remote_check_dir/build-metadata" >/dev/null 2>&1 || {
        controller_commit=unknown
        STATUS_MODEL_DIAGNOSTIC "REMOTE_WORKER_PROVENANCE_STAGE_FAILED node=$HOST_NODE"
      }
  fi
  printf -v provenance_env ' UU_REMOTE_WORKER_PROVENANCE=true UU_REMOTE_PROVENANCE_TARGET=%q UU_REMOTE_PROVENANCE_KIND=host UU_REMOTE_PROVENANCE_OWNER_NODE=%q UU_CONTROLLER_COMMIT=%q UU_WORKER_BUILD_METADATA=%q UU_INSTALLED_BUILD_METADATA=/etc/ultimate-updater/build-metadata' \
    "host:$HOST_NODE" "$HOST_NODE" "$controller_commit" "$remote_check_dir/build-metadata"
  remote_status_env+="$provenance_env"
  [[ "${UU_REMOTE_TRACE:-false}" == true ]] && remote_status_env=" UU_REMOTE_TRACE=true$remote_status_env"
  [[ "${UU_WINDOWS_HISTORY_ONLY:-false}" == true ]] && remote_status_env=" UU_WINDOWS_HISTORY_ONLY=true$remote_status_env"
  REMOTE_TRACE "host=host:$HOST_NODE step=helper_copy rc=0"
  # Preserve the scheduler context on the remote worker.  Read-only checks
  # intentionally use initial-inventory; explicitly selected normal checks
  # use scheduler.  The separate marker is required for notification policy
  # and must not be inferred from the source alone.
  case "${UU_JOB_SOURCE:-}" in
    initial-inventory|scheduler)
      remote_status_env=" UU_JOB_SOURCE=${UU_JOB_SOURCE} REMOTE_JOB_SOURCE=${UU_JOB_SOURCE}$remote_status_env"
      ;;
  esac
  [[ "${UU_JOB_SOURCE:-}" == initial-inventory ]] &&
    remote_status_env=" REMOTE_INITIAL_INVENTORY=true$remote_status_env"
  [[ "${UU_SCHEDULED_CHECK:-false}" == true ]] &&
    remote_status_env=" UU_SCHEDULED_CHECK=true$remote_status_env"
  [[ "${UU_NONINTERACTIVE:-false}" == true ]] &&
    remote_status_env=" UU_NONINTERACTIVE=true$remote_status_env"
  [[ "${UU_API_ACTION:-}" == check-all ]] &&
    remote_status_env=" UU_API_ACTION=check-all$remote_status_env"
  # Stage guest-specific helpers with the remote worker. The check script
  # itself is streamed via stdin, so using helpers already installed on the
  # remote node could mix versions during a cluster-wide check.
  if [[ -f "$QGA_EXEC_SCRIPT" ]]; then
    if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" \
      "$QGA_EXEC_SCRIPT" "$HOST:$remote_check_dir/qga-guest-exec.sh" >/dev/null 2>&1; then
      CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 \
        "$HOST" -p "$SSH_PORT" \
        "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
      echo -e "${RD}Could not prepare QGA helper on remote host $HOST${CL}"
      STATUS_MODEL_RECORD "$HOST_ID" host ssh true "" "" "null" "null" error \
        REMOTE_HELPER_TRANSFER_FAILED \
        "Could not transfer qga-guest-exec.sh to $HOST_NODE" "$HOST_NODE"
      return 1
    fi
    remote_guest_helper_env+=" UU_QGA_EXEC_SCRIPT='$remote_check_dir/qga-guest-exec.sh'"
  fi

  if [[ -f "$WINDOWS_UPDATE_FILE" ]]; then
    if ! CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" \
      "$WINDOWS_UPDATE_FILE" "$HOST:$remote_check_dir/windows-update.sh" >/dev/null 2>&1; then
      CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 \
        "$HOST" -p "$SSH_PORT" \
        "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || true
      echo -e "${RD}Could not prepare Windows helper on remote host $HOST${CL}"
      STATUS_MODEL_RECORD "$HOST_ID" host ssh true "" "" "null" "null" error \
        REMOTE_HELPER_TRANSFER_FAILED \
        "Could not transfer windows-update.sh to $HOST_NODE" "$HOST_NODE"
      return 1
    fi
    remote_guest_helper_env+=" WINDOWS_UPDATE_FILE='$remote_check_dir/windows-update.sh'"
  fi

  remote_runtime_env="${remote_runtime_env}${remote_guest_helper_env}"

  if CHECK_REMOTE_JOB_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" \
    "printf '%s\\n' \"REMOTE_CHECK_START node=$HOST_NODE\" >> '$remote_diagnostics_file'; UU_DEFER_NOTIFICATION=true UU_REMOTE_DEFER_STATUS_FINISH=true TAG_FILTER_FILE='$remote_check_dir/tag-filter.sh'$remote_runtime_env$remote_status_env timeout '$remote_job_timeout' bash -s -- host; remote_rc=\$?; printf '%s\\n' \"REMOTE_CHECK_RETURN node=$HOST_NODE rc=\$remote_rc\" >> '$remote_diagnostics_file'; finish_rc=0; finish_error_file='$remote_check_dir/status-finish.error'; printf '%s\\n' \"STATUS_MODEL_FINISH_START node=$HOST_NODE script=$remote_check_dir/status-model.sh file=$remote_check_dir/status.json records=$remote_check_dir/status.records\" >> '$remote_diagnostics_file'; if [[ -f '$remote_check_dir/status-model.sh' ]]; then STATUS_MODEL_NODE='$HOST_NODE'; STATUS_MODEL_FILE='$remote_check_dir/status.json'; STATUS_MODEL_RECORD_FILE='$remote_check_dir/status.records'; . '$remote_check_dir/status-model.sh'; STATUS_MODEL_FINISH >/dev/null 2>\"\$finish_error_file\" || finish_rc=\$?; else finish_rc=1; printf '%s\\n' 'status-model script missing' > \"\$finish_error_file\"; fi; finish_reason=none; if [[ -s \"\$finish_error_file\" ]]; then finish_reason=\$(tr '\\n' ' ' < \"\$finish_error_file\" | cut -c1-500); fi; finish_exists=false; [[ -s '$remote_check_dir/status.json' ]] && finish_exists=true; finish_size=0; [[ -e '$remote_check_dir/status.json' ]] && finish_size=\$(stat -c '%s' '$remote_check_dir/status.json' 2>/dev/null || printf '0'); printf '%s\\n' \"STATUS_MODEL_FINISH_END node=$HOST_NODE rc=\$finish_rc exists=\$finish_exists size=\$finish_size reason=\$finish_reason\" >> '$remote_diagnostics_file'; if [[ \"\$remote_rc\" -eq 0 && \"\$finish_rc\" -ne 0 ]]; then remote_rc=\$finish_rc; fi;$remote_status_validation printf '%s\\n' \"COMPLETION_WRITE node=$HOST_NODE rc=\$remote_rc\" >> '$remote_diagnostics_file'; printf '%s\\n' \"\$remote_rc\" > '$remote_done_file'; rm -f -- \"\$finish_error_file\"; exit \"\$remote_rc\"" < "$0"; then
    remote_status=0
  else
    remote_status=$?
  fi
  REMOTE_TRACE "host=host:$HOST_NODE step=remote_launch rc=$remote_status"
  CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_SSH_RETURN node=$HOST_NODE rc=$remote_status"
  CENTRAL_REMOTE_PHASE "CENTRAL_COMPLETION_FETCH_START node=$HOST_NODE"
  remote_done_value=""
  for remote_status_attempt in 1 2 3; do
    remote_done_transport_rc=0
    remote_done_value=$(CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "cat -- '$remote_done_file'" 2>"$remote_done_error_file") || remote_done_transport_rc=$?
    REMOTE_TRACE "host=host:$HOST_NODE step=completion_fetch attempt=$remote_status_attempt rc=$remote_done_transport_rc found=$([[ "$remote_done_value" =~ ^[0-9]+$ ]] && echo true || echo false)"
    if [[ "$remote_done_value" =~ ^[0-9]+$ ]]; then
      remote_done_found=true
      break
    fi
    sleep 0.2
  done
  CENTRAL_REMOTE_PHASE "CENTRAL_COMPLETION_FETCH_END node=$HOST_NODE rc=$remote_done_transport_rc found=$remote_done_found value=${remote_done_value:-unknown}"
  REMOTE_TRACE "host=host:$HOST_NODE step=completion_fetch found=$remote_done_found rc=$remote_done_transport_rc"
  if [[ -n "$remote_done_value" && "$remote_done_value" != "$remote_status" ]]; then
    remote_status="$remote_done_value"
  fi
  REMOTE_TRACE "host=host:$HOST_NODE step=remote_rc value=${remote_done_value:-$remote_status}"
  CENTRAL_REMOTE_PHASE "CENTRAL_STATUS_FETCH_START node=$HOST_NODE"
  for remote_status_attempt in 1 2 3; do
    remote_status_transport_rc=0
    if CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "$HOST:$remote_check_dir/status.json" "$remote_status_file" > /dev/null 2>"$remote_status_error_file"; then
      remote_status_transport_rc=0
      REMOTE_TRACE "host=host:$HOST_NODE step=status_fetch attempt=$remote_status_attempt rc=0 found=true"
      break
    fi
    remote_status_transport_rc=$?
    REMOTE_TRACE "host=host:$HOST_NODE step=status_fetch attempt=$remote_status_attempt rc=$remote_status_transport_rc"
    [[ "$remote_status_attempt" -lt 3 ]] && sleep 0.2
  done
  local remote_status_file_found=false
  [[ -e "$remote_status_file" ]] && remote_status_file_found=true
  CENTRAL_REMOTE_PHASE "CENTRAL_STATUS_FETCH_END node=$HOST_NODE rc=$remote_status_transport_rc found=$remote_status_file_found"
  REMOTE_TRACE "host=host:$HOST_NODE step=status_fetch found=$remote_status_file_found rc=$remote_status_transport_rc"
  CENTRAL_REMOTE_PHASE "CENTRAL_DIAGNOSTICS_FETCH_START node=$HOST_NODE"
  for remote_diagnostics_attempt in 1 2 3; do
    remote_diagnostics_transport_rc=0
    if CHECK_REMOTE_SCP -q -o BatchMode=yes -o ConnectTimeout=5 -P "$SSH_PORT" "$HOST:$remote_diagnostics_file" "$remote_diagnostics_local_file" > /dev/null 2>"$remote_diagnostics_error_file"; then
      remote_diagnostics_transport_rc=0
      REMOTE_TRACE "host=host:$HOST_NODE step=diagnostics_fetch attempt=$remote_diagnostics_attempt rc=0 found=true"
      break
    fi
    remote_diagnostics_transport_rc=$?
    REMOTE_TRACE "host=host:$HOST_NODE step=diagnostics_fetch attempt=$remote_diagnostics_attempt rc=$remote_diagnostics_transport_rc"
    [[ "$remote_diagnostics_attempt" -lt 3 ]] && sleep 0.2
  done
  local remote_diagnostics_file_found=false
  [[ -e "$remote_diagnostics_local_file" ]] && remote_diagnostics_file_found=true
  CENTRAL_REMOTE_PHASE "CENTRAL_DIAGNOSTICS_FETCH_END node=$HOST_NODE rc=$remote_diagnostics_transport_rc found=$remote_diagnostics_file_found"
  REMOTE_TRACE "host=host:$HOST_NODE step=diagnostics_fetch found=$remote_diagnostics_file_found rc=$remote_diagnostics_transport_rc"
  if [[ -e "$remote_diagnostics_local_file" ]]; then
    remote_diagnostics_found=true
    remote_diagnostics_size=$(stat -c '%s' "$remote_diagnostics_local_file" 2>/dev/null || printf '0')
    PERSIST_REMOTE_WORKER_PROVENANCE_FROM_FILE "$remote_diagnostics_local_file" "host:$HOST_NODE" host "$HOST_NODE" || true
  fi
  if [[ -e "$remote_status_file" ]]; then
    remote_status_found=true
    remote_status_size=$(stat -c '%s' "$remote_status_file" 2>/dev/null || printf '0')
  fi
  if [[ -s "$remote_status_file" ]]; then
    if ! STATUS_MODEL_IMPORT_FILE "$remote_status_file" cluster-check; then
      remote_json_result=invalid
      remote_diag_level=failure
      remote_failure_class=invalid-json
      echo -e "${RD}$HOST_NODE ($HOST): remote check status was invalid and could not be imported.${CL}"
      STATUS_MODEL_RECORD "$HOST_ID" host ssh true "" "" "null" "null" error REMOTE_STATUS_IMPORT_FAILED "$HOST_NODE ($HOST): remote check status was invalid and could not be imported" "$HOST_NODE"
    else
      remote_json_result=valid
      REMOTE_TRACE "host=host:$HOST_NODE step=result_import rc=0"
      if python3 - "$remote_status_file" "$HOST_NODE" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)

node_id = f"host:{sys.argv[2]}"
for target in payload.get("targets", []):
    if not isinstance(target, dict):
        continue
    target_id = str(target.get("id") or "")
    is_node = target_id == node_id or target.get("type") == "host" and str(target.get("node") or "") == sys.argv[2]
    if is_node and target.get("reachable") is True and target.get("check_status") in ("ok", "updates_available"):
        raise SystemExit(0)
raise SystemExit(1)
PY
      then
        remote_node_status_ok=true
      fi
      if [[ "$remote_status" -ne 0 && "${DEBUG:-false}" == true ]]; then
        REMOTE_STATUS_FAILURE_SUMMARY "$remote_status_file" "$HOST_NODE"
      fi
    fi
    rm -f -- "$remote_status_file"
  elif [[ "$remote_status" -eq 0 ]]; then
    remote_diag_level=failure
    if [[ "$remote_done_found" != true ]]; then
      if [[ "$remote_done_transport_rc" -eq 124 ]]; then
        remote_failure_class=timeout
      elif [[ "$remote_done_transport_rc" -ne 0 ]]; then
        remote_failure_class=ssh-retrieval-failed
      else
        remote_failure_class=completion-marker-missing
      fi
    elif [[ "$remote_status_transport_rc" -eq 124 ]]; then
      remote_failure_class=timeout
    elif [[ "$remote_status_transport_rc" -ne 0 ]]; then
      remote_failure_class=scp-retrieval-failed
    else
      remote_failure_class=status-file-missing
    fi
    echo -e "${RD}$HOST_NODE ($HOST): remote check completed but status result could not be retrieved.${CL}"
    STATUS_MODEL_RECORD "$HOST_ID" host ssh true "" "" "null" "null" error REMOTE_STATUS_IMPORT_FAILED "$HOST_NODE ($HOST): remote check completed but status result could not be retrieved" "$HOST_NODE"
  else
    remote_json_result=not-retrieved
    remote_failure_class=remote-rc-nonzero
  fi
  if [[ "$remote_done_found" != true ]]; then
    remote_diag_level=failure
    if [[ "$remote_done_transport_rc" -eq 124 ]]; then
      remote_failure_class=timeout
    elif [[ "$remote_done_transport_rc" -ne 0 ]]; then
      remote_failure_class=ssh-retrieval-failed
    else
      remote_failure_class=completion-marker-missing
    fi
  fi
  if [[ "$remote_done_found" == true && "$remote_status" -ne 0 ]]; then
    remote_diag_level=failure
    case "$remote_status" in
      86) remote_failure_class=status-file-missing-after-finalization ;;
      87) remote_failure_class=invalid-json-after-finalization ;;
      *) remote_failure_class=remote-rc-nonzero ;;
    esac
  fi
  if [[ ("${DEBUG:-false}" == true || "${UU_REMOTE_TRACE:-false}" == true) && "$remote_diagnostics_found" == true ]]; then
    while IFS= read -r remote_diagnostic_line; do
      [[ -n "$remote_diagnostic_line" ]] || continue
      printf 'Remote status model: node=%s %s\n' "$HOST_NODE" "$remote_diagnostic_line"
    done < "$remote_diagnostics_local_file"
  elif [[ "${DEBUG:-false}" == true && "$remote_diagnostics_found" != true ]]; then
    printf 'Remote status model diagnostics unavailable: node=%s transport_rc=%s\n' \
      "$HOST_NODE" "$remote_diagnostics_transport_rc"
  fi
  REMOTE_STATUS_DIAGNOSTICS "$remote_diag_level" "$HOST_NODE" "$HOST" "$remote_check_dir" \
    "$remote_done_file" "$remote_check_dir/status.json" "$remote_done_found" \
    "$remote_done_value" "$remote_status_found" "$remote_status_size" \
    "$remote_done_transport_rc" "$remote_status_transport_rc" "$remote_json_result" "$remote_cleanup_state" "$remote_failure_class" \
    "$remote_diagnostics_found" "$remote_diagnostics_size" "$remote_diagnostics_transport_rc"
  rm -f -- "$remote_status_file"
  rm -f -- "$remote_diagnostics_local_file" "$remote_done_error_file" "$remote_status_error_file" "$remote_diagnostics_error_file"
  CENTRAL_REMOTE_PHASE "CENTRAL_CLEANUP_START node=$HOST_NODE"
  remote_cleanup_state=started
  local remote_cleanup_rc=0
  CHECK_REMOTE_SSH -q -o BatchMode=yes -o ConnectTimeout=5 "$HOST" -p "$SSH_PORT" "rm -rf -- '$remote_check_dir'" >/dev/null 2>&1 || remote_cleanup_rc=$?
  remote_cleanup_state=completed
  CENTRAL_REMOTE_PHASE "CENTRAL_CLEANUP_END node=$HOST_NODE rc=$remote_cleanup_rc"
  REMOTE_STATUS_DIAGNOSTICS "$remote_diag_level" "$HOST_NODE" "$HOST" "$remote_check_dir" \
    "$remote_done_file" "$remote_check_dir/status.json" "$remote_done_found" \
    "$remote_done_value" "$remote_status_found" "$remote_status_size" \
    "$remote_done_transport_rc" "$remote_status_transport_rc" "$remote_json_result" "$remote_cleanup_state" "$remote_failure_class" \
    "$remote_diagnostics_found" "$remote_diagnostics_size" "$remote_diagnostics_transport_rc"
  if [[ "$remote_status" -ne 0 && "$remote_node_status_ok" != true ]]; then
    STATUS_MODEL_RECORD "$HOST_ID" host ssh true "" "" "null" "null" error REMOTE_CHECK_FAILED "$HOST_NODE ($HOST): remote check exited with $remote_status" "$HOST_NODE"
  fi
  REMOTE_TRACE "host=host:$HOST_NODE step=result_emitted value=$remote_node_status_ok"
  CENTRAL_REMOTE_PHASE "CENTRAL_REMOTE_END node=$HOST_NODE rc=$remote_status phase=complete cleanup_rc=$remote_cleanup_rc"
  REMOTE_TRACE "host=host:$HOST_NODE step=check_host_exit rc=$remote_status"
  return "$remote_status"
}

CHECK_HOST_ITSELF () {
  STATUS_MODEL_GUEST_NAME=""
  REBOOT_REQUIRED=false
  local STATUS_HOST_NAME="${STATUS_MODEL_NODE:-$HOSTNAME}" apt_check_rc apt_failure_rc apt_failure_reason
  if declare -f STATUS_MODEL_CAPTURE_TARGET_GENERATION >/dev/null 2>&1; then
    STATUS_MODEL_CAPTURE_TARGET_GENERATION "host:$STATUS_HOST_NAME" || true
  fi
  # Counts come from a read-only structured query after refreshing only the
  # local APT package lists.  No package installation or lifecycle action is
  # performed by a check.
  if READ_APT_UPDATE_COUNTS; then
    :
  else
    apt_check_rc=$?
    apt_failure_rc="${APT_CHECK_FAILURE_RC:-$apt_check_rc}"
    [[ "$apt_failure_rc" =~ ^[1-9][0-9]*$ ]] || apt_failure_rc=1
    apt_failure_reason="${APT_CHECK_FAILURE_REASON:-APT_COUNT_UNAVAILABLE}"
    STATUS_MODEL_RECORD "host:$STATUS_HOST_NAME" host local true "" apt "null" "null" error APT_COUNT_UNAVAILABLE \
      "Could not determine APT update counts from package metadata ($apt_failure_reason)" \
      "$STATUS_HOST_NAME" "$STATUS_HOST_NAME"
    STATUS_MODEL_DIAGNOSTIC "HOST_APT_CHECK_FAILED node=$STATUS_HOST_NAME reason=$apt_failure_reason rc=$apt_failure_rc"
    printf 'HOST_APT_CHECK_FAILED node=%s reason=%s rc=%s\n' \
      "$STATUS_HOST_NAME" "$apt_failure_reason" "$apt_failure_rc" >&2
    return "$apt_failure_rc"
  fi
  if [[ $SECURITY_APT_UPDATES != 0 ]]; then SECURITY_UPDATES_AVALABLE=true; fi
  if [[ -f /var/run/reboot-required || -f /var/run/reboot-required.pkgs ]] ||
    HOST_KERNEL_REBOOT_REQUIRED; then
    REBOOT_REQUIRED=true
  fi
  if [[ $SECURITY_APT_UPDATES != 0 || $NORMAL_APT_UPDATES != 0 || $REBOOT_REQUIRED == true ]]; then
    echo -e "\n${BL}Host${CL} : ${GN}$HOSTNAME${CL}"
  fi
  if [[ $REBOOT_REQUIRED == true ]]; then echo -e "${OR} Reboot required${CL}"; fi
  local HOST_UPDATES=$((SECURITY_APT_UPDATES + NORMAL_APT_UPDATES))
  local HOST_STATUS=ok
  [[ "$HOST_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]] && HOST_STATUS=updates_available
  local HOST_OS
  HOST_OS=$(awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/, "", $2); print $2; exit}' /etc/os-release 2>/dev/null)
  if [[ "$HOST_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]]; then
    PRINT_UPDATE_SPLIT "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES"
  fi
  # STATUS_MODEL_RECORD is positional: error code, error message, node,
  # display name, normal count, security count.  Keep the host name in both
  # identity positions so the split is not shifted during serialization.
  STATUS_MODEL_RECORD "host:$STATUS_HOST_NAME" host local true "${HOST_OS:-unknown}" apt "$HOST_UPDATES" "${REBOOT_REQUIRED:-false}" "$HOST_STATUS" "" "" "$STATUS_HOST_NAME" "$STATUS_HOST_NAME" "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES" "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
}

# Proxmox kernel packages can install a new bootable kernel without leaving
# Debian's /var/run/reboot-required marker.  Compare the currently running
# kernel with the newest kernel selected by proxmox-boot-tool.  Respect an
# explicit manual kernel selection; it is an intentional administrator choice.
HOST_KERNEL_REBOOT_REQUIRED () {
  local current_kernel newest_kernel manual_kernels automatic_kernels candidates kernel
  current_kernel=$(uname -r 2>/dev/null || true)
  [[ -n "$current_kernel" ]] || return 1

  if command -v proxmox-boot-tool >/dev/null 2>&1; then
    manual_kernels=$(proxmox-boot-tool kernel list 2>/dev/null | awk '
      /Manually selected kernels:/ {section="manual"; next}
      /Automatically selected kernels:/ {section="automatic"; next}
      section == "manual" && $1 ~ /^[0-9].*-pve$/ {print $1}
    ')
    automatic_kernels=$(proxmox-boot-tool kernel list 2>/dev/null | awk '
      /Manually selected kernels:/ {section="manual"; next}
      /Automatically selected kernels:/ {section="automatic"; next}
      section == "automatic" && $1 ~ /^[0-9].*-pve$/ {print $1}
    ')
    if [[ -n "$manual_kernels" ]]; then
      candidates=$manual_kernels
    else
      candidates=$automatic_kernels
    fi
  else
    candidates=$(find /boot -maxdepth 1 -type f -name 'vmlinuz-*-pve' -printf '%f\n' 2>/dev/null |
      sed 's/^vmlinuz-//')
  fi

  while IFS= read -r kernel; do
    [[ -n "$kernel" && -e "/boot/vmlinuz-$kernel" ]] || continue
    if [[ -z "$newest_kernel" ]] || dpkg --compare-versions "$kernel" gt "$newest_kernel"; then
      newest_kernel=$kernel
    fi
  done <<< "$candidates"

  [[ -n "$newest_kernel" && "$newest_kernel" != "$current_kernel" ]]
}

# Return success when the target was handled as either a confirmed template
# or an unverifiable configuration. A normal guest returns 1 so callers can
# continue through their existing check path.
CHECK_PROXMOX_GUEST_PREFLIGHT() {
  local kind="$1" target="$2" result name transport=none resolved_type owner_rc=0
  name="$target"
  if declare -F cluster_target_resolve >/dev/null 2>&1 &&
    { [[ -n "${UU_CLUSTER_RESOURCES_JSON:-}" ]] || command -v pvesh >/dev/null 2>&1 ||
      [[ -r /etc/pve/corosync.conf ]]; }; then
    if cluster_target_resolve "$target"; then
      resolved_type="$CLUSTER_TARGET_KIND"
      [[ "$resolved_type" != container ]] || resolved_type=lxc
      if [[ "$resolved_type" != "$kind" ]]; then
        owner_rc=46
        STATUS_MODEL_LAST_OWNER_RECONCILIATION=guest_type_changed
      elif ! declare -F STATUS_MODEL_RECONCILE_GUEST_OWNER >/dev/null 2>&1 ||
        ! STATUS_MODEL_RECONCILE_GUEST_OWNER "$target" "$kind" "$CLUSTER_TARGET_NODE"; then
        owner_rc=46
        [[ -n "${STATUS_MODEL_LAST_OWNER_RECONCILIATION:-}" ]] ||
          STATUS_MODEL_LAST_OWNER_RECONCILIATION=owner_reconciliation_unavailable
      fi
    else
      owner_rc=$?
      STATUS_MODEL_LAST_OWNER_RECONCILIATION=cluster_owner_unverified
    fi
    if [[ "$owner_rc" -ne 0 ]]; then
      CHECK_FAILURE=1
      mark_check_hard_failure
      printf '⚠ Could not safely verify the current owner of %s %s (%s); package check skipped.\n' \
        "${kind^^}" "$target" "${STATUS_MODEL_LAST_OWNER_RECONCILIATION:-owner_unverified}" >&2
      return 0
    fi
  fi
  if declare -F PROXMOX_GUEST_TEMPLATE_CLASSIFY >/dev/null 2>&1; then
    PROXMOX_GUEST_TEMPLATE_CLASSIFY "$kind" "$target"
    result=$?
  else
    PROXMOX_GUEST_TEMPLATE_STATE=unknown
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=runtime_unavailable
    result=46
  fi
  if declare -F cluster_target_guest_name >/dev/null 2>&1; then
    local resolved
    resolved=$(cluster_target_guest_name "$target" 2>/dev/null || true)
    [[ -n "$resolved" ]] && name="$resolved"
  fi
  STATUS_MODEL_GUEST_NAME="$name"
  [[ "$kind" != lxc ]] || transport=pct
  [[ "$kind" != vm ]] || transport=qga
  case "$result" in
    0) return 1 ;;
    10)
      STATUS_MODEL_RECORD "$target" "$kind" none false "" "" "null" "null" \
        not_checked TEMPLATE_TARGET "$kind $target is a Proxmox template and is not an executable check target" \
        "${STATUS_MODEL_NODE:-$HOSTNAME}" "$name"
      printf '⏩ %s %s is a Proxmox template; package check skipped.\n' "${kind^^}" "$target"
      return 0
      ;;
    *)
      CHECK_FAILURE=1
      STATUS_MODEL_RECORD "$target" "$kind" "$transport" false "" "" "null" "null" \
        error PROXMOX_GUEST_CONFIG_UNVERIFIED \
        "Could not verify the current Proxmox configuration of $kind $target (${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-unknown error}); package check skipped" \
        "${STATUS_MODEL_NODE:-$HOSTNAME}" "$name"
      printf '⚠ Could not verify whether %s %s is an executable Proxmox guest; package check skipped.\n' \
        "${kind^^}" "$target" >&2
      return 0
      ;;
  esac
}

## Container ##
# Container Check Start
CONTAINER_CHECK_START () {
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  local lifecycle_failure=0 lifecycle_message resolved_guest_name lifecycle_probe lifecycle_marker=""
  local should_start=false restore_stopped=false
  # Get the list of containers
  CONTAINERS=$(pct list | tail -n +2 | cut -f1 -d' ')
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
    UU_FILTER_SCOPE=check UU_FILTER_ELIGIBLE_IDS="$CONTAINERS" export UU_FILTER_SCOPE UU_FILTER_ELIGIBLE_IDS
  fi
  # Loop through the containers
  if ! [[ -d $CHECK_TEMP_DIR/ ]]; then mkdir -p -- "$CHECK_TEMP_DIR"; fi
  for CONTAINER in $CONTAINERS; do
    if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && ! TARGET_SELECTION_ALLOWS check "$CONTAINER" "$CONTAINERS"; then
      continue
    elif guest_id_matches "$EXCLUDED" "$CONTAINER"; then
      continue
    elif [[ "$ONLY" != "" ]] && ! guest_id_matches "$ONLY" "$CONTAINER"; then
      continue
    elif CHECK_PROXMOX_GUEST_PREFLIGHT lxc "$CONTAINER"; then
      :
    else
      # Resolve display metadata for this target before any record is written.
      # The global name variable is deliberately reset for every container so
      # a stopped or unreadable guest cannot inherit the previous guest name.
      resolved_guest_name=""
      STATUS_MODEL_GUEST_NAME="$CONTAINER"
      if declare -f cluster_target_guest_name >/dev/null 2>&1; then
        resolved_guest_name=$(cluster_target_guest_name "$CONTAINER" 2>/dev/null || true)
        [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
      fi
      if ! STATUS=$(timeout 10 pct status "$CONTAINER" 2>/dev/null); then
        echo -e "${RD}Could not read state for LXC $CONTAINER; recording an unavailable check${CL}"
        STATUS_MODEL_RECORD "$CONTAINER" lxc pct false "" "" "null" "null" error PROXMOX_STATUS_UNAVAILABLE \
          "Could not read state for LXC $CONTAINER" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        continue
      fi
      if ! CHECK_RECONCILE_EXISTING_TASK lxc "$CONTAINER"; then
        CHECK_RECORD_LIFECYCLE_FAILURE lxc "$CONTAINER" \
          "Could not reconcile the previous Proxmox task for LXC $CONTAINER (${PROXMOX_TASK_LAST_DIAGNOSTIC:-guest_state_unverified})"
        continue
      fi
      if [[ "$STATUS" == "status: stopped" && "${INITIAL_INVENTORY:-false}" == true ]]; then
        STATUS_MODEL_RECORD "$CONTAINER" lxc pct false "" "" "null" "null" not_checked STOPPED_READ_ONLY "LXC $CONTAINER is stopped; initial inventory did not start it" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      elif [[ "$STATUS" == "status: stopped" ]]; then
        lifecycle_failure=0; lifecycle_message=""; lifecycle_marker=""
        should_start=false
        [[ "$STOPPED" == true || "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == running ]] && should_start=true
        if [[ "$should_start" != true ]]; then
          STATUS_MODEL_RECORD "$CONTAINER" lxc pct false "" "" "null" "null" not_checked STOPPED_READ_ONLY \
            "LXC $CONTAINER is stopped; configured check does not start it" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
          continue
        fi
        restore_stopped=true
        [[ "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == running ]] && restore_stopped=false
        if ! RUN_PROXMOX_COMMAND pct start "$CONTAINER"; then
          CHECK_RECORD_LIFECYCLE_FAILURE lxc "$CONTAINER" "Could not start LXC $CONTAINER for check"
          continue
        fi
        if lifecycle_probe=$(PROXMOX_GUEST_WAIT_READY CHECK_GUEST_LIFECYCLE_READINESS_ONLY lxc "$CONTAINER"); then
          lifecycle_marker="${lifecycle_probe##*|}"
          if CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD lxc "$CONTAINER" "$lifecycle_marker"; then
            if ! CHECK_CONTAINER "$CONTAINER"; then CHECK_FAILURE=1; fi
          else
            lifecycle_failure=1
            lifecycle_message="LXC $CONTAINER task state could not be verified after start; package check was skipped (${PROXMOX_TASK_LAST_DIAGNOSTIC:-task_unverified})"
          fi
        else
          lifecycle_failure=1
          lifecycle_message="LXC $CONTAINER did not reach a verified operational state; no package check or lifecycle restore was attempted"
        fi
        if [[ "$lifecycle_failure" == 0 && "$restore_stopped" == true ]] &&
          ! CHECK_RESTORE_STOPPED_GUEST lxc "$CONTAINER" "$lifecycle_marker"; then
          lifecycle_failure=1
          lifecycle_message="LXC $CONTAINER changed lifecycle or could not be safely restored to stopped state; no forced stop was attempted"
        fi
        if [[ "$lifecycle_failure" -ne 0 ]]; then
          CHECK_RECORD_LIFECYCLE_FAILURE lxc "$CONTAINER" "$lifecycle_message"
        fi
      elif [[ "$STATUS" == "status: running" ]]; then
        if [[ "$RUNNING" == true || "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == stopped ]]; then
          lifecycle_marker="$CHECK_RECOVERED_TASK_BOOT_MARKER"
          if ! CHECK_CONTAINER "$CONTAINER"; then
            CHECK_FAILURE=1
          fi
          if [[ "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == stopped && -n "$lifecycle_marker" ]] &&
            ! CHECK_RESTORE_STOPPED_GUEST lxc "$CONTAINER" "$lifecycle_marker"; then
            CHECK_RECORD_LIFECYCLE_FAILURE lxc "$CONTAINER" \
              "LXC $CONTAINER could not be safely restored to its previously stopped state"
          fi
        else
          STATUS_MODEL_RECORD "$CONTAINER" lxc pct false "" "" "null" "null" not_checked RUNNING_DISABLED \
            "LXC $CONTAINER is running; configured check does not check it" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        fi
      else
        STATUS_MODEL_RECORD "$CONTAINER" lxc pct false "" "" "null" "null" error CHECK_STATE \
          "Unsupported LXC state for $CONTAINER: $STATUS" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      fi
    fi
  done
  rm -f -- "$CHECK_TEMP_DIR/temp" "$CHECK_TEMP_DIR/pct-config.error" "$CHECK_TEMP_DIR/hostname.error"
}

# Container Check
CHECK_CONTAINER_FAILURE() {
  local message="${1:-LXC check command failed}"
  local error_code="${2:-CHECK_COMMAND_FAILED}" command_rc="${3:-}"
  if [[ "$command_rc" =~ ^[0-9]+$ ]]; then
    STATUS_MODEL_DIAGNOSTIC "PACKAGE_CHECK_FAILURE target=lxc:$CONTAINER code=$error_code rc=$command_rc"
  else
    STATUS_MODEL_DIAGNOSTIC "PACKAGE_CHECK_FAILURE target=lxc:$CONTAINER code=$error_code rc=unknown"
  fi
  STATUS_MODEL_RECORD "$CONTAINER" lxc pct true "${OS:-unknown}" "" "null" "null" error "$error_code" "$message"
  CHECK_FAILURE=1
  return 1
}

GUEST_CONNECTIVITY_FAILURE() {
  local kind="$1" target="$2"
  local transport="${4:-pct}"
  local error_code="${UU_CONNECTIVITY_ERROR_CODE:-CONNECTIVITY_FAILED}"
  local detail="${UU_CONNECTIVITY_ERROR_MESSAGE:-The configured connectivity probe failed; DNS versus packet/connectivity failure could not be determined.}"
  local message="${kind} $target connectivity check failed: $detail"
  local reachable="${UU_CONNECTIVITY_REACHABLE:-null}"
  if declare -F STATUS_MODEL_DIAGNOSTIC >/dev/null 2>&1; then
    STATUS_MODEL_DIAGNOSTIC "CONNECTIVITY_CHECK_FAILURE target=${kind,,}:$target transport=$transport code=$error_code exit_code=${UU_CONNECTIVITY_ERROR_RC:-unknown} reachable=$reachable"
  fi
  if [[ "${INITIAL_INVENTORY:-false}" == true ]]; then
    STATUS_MODEL_RECORD "$target" "${kind,,}" "$transport" "$reachable" "${OS:-unknown}" "" "null" "null" \
      not_checked "$error_code" "$message; package check skipped" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "${STATUS_MODEL_GUEST_NAME:-}"
    printf '⚠ %s; package check skipped.\n' "$message" >&2
    return 0
  fi
  STATUS_MODEL_RECORD "$target" "${kind,,}" "$transport" "$reachable" "${OS:-unknown}" "" "null" "null" \
    error "$error_code" "$message; package check skipped" \
    "${STATUS_MODEL_NODE:-$HOSTNAME}" "${STATUS_MODEL_GUEST_NAME:-}"
  printf '⚠ %s; package check skipped.\n' "$message" >&2
  CHECK_FAILURE=1
  return 1
}

CHECK_CONTAINER () {
  if [[ "$RDU" != true || -n "${1:-}" ]]; then
    CONTAINER=$1
  else
    CONTAINER=$(awk -F'"' '/^CONTAINER=/ {print $2}' "$TEMP_STATE_DIR/var")
  fi
  if CHECK_PROXMOX_GUEST_PREFLIGHT lxc "$CONTAINER"; then return 0; fi
  if declare -f STATUS_MODEL_CAPTURE_TARGET_GENERATION >/dev/null 2>&1; then
    STATUS_MODEL_CAPTURE_TARGET_GENERATION "$CONTAINER" || true
  fi
  local CONTAINER_UPDATES=0 CONTAINER_NORMAL_UPDATES=null CONTAINER_SECURITY_UPDATES=null
  local OS_VERSION="" OS_RELEASE="" OS_RELEASE_ID="" OS_RELEASE_PRETTY="" OS_DISPLAY=""
  local apt_count_rc apt_error_file apt_error_output apt_error_phase apt_error_rc apt_error_code apt_failure_message apt_parse_rc
  local CONTAINER_STATUS=ok CONTAINER_REBOOT=false pct_config_error resolved_guest_name
  STATUS_MODEL_GUEST_NAME="$CONTAINER"
  if declare -f cluster_target_guest_name >/dev/null 2>&1; then
    resolved_guest_name=$(cluster_target_guest_name "$CONTAINER" 2>/dev/null || true)
    [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
  fi
  if ! mkdir -p -- "$CHECK_TEMP_DIR"; then
    CHECK_CONTAINER_FAILURE "Could not initialize temporary LXC check directory for $CONTAINER"
    return
  fi
  if ! pct config "$CONTAINER" > "$CHECK_TEMP_DIR/temp" 2>"$CHECK_TEMP_DIR/pct-config.error"; then
    pct_config_error=$(tr '\n' ' ' < "$CHECK_TEMP_DIR/pct-config.error" 2>/dev/null | sed 's/[[:space:]]\+/ /g' | cut -c1-300)
    CHECK_CONTAINER_FAILURE "Could not read configuration for LXC $CONTAINER${pct_config_error:+: $pct_config_error}"
    return
  fi
  OS=$(awk '/^ostype/' "$CHECK_TEMP_DIR/temp" | cut -d' ' -f2)
  OS_DISPLAY="$OS"
  if ! NAME=$(RUN_PCT_COMMAND "$CONTAINER" hostname 2>"$CHECK_TEMP_DIR/hostname.error"); then
    # The guest hostname is display metadata, not a prerequisite for the
    # package check.  A broken/missing hostname command must not turn an
    # otherwise checkable container into CHECK_COMMAND_FAILED.  Prefer the
    # Proxmox config, then the inventory name, and finally the target ID.
    NAME=$(awk -F': ' '$1 == "hostname" {print $2; exit}' "$CHECK_TEMP_DIR/temp" 2>/dev/null || true)
    NAME="${NAME:-$STATUS_MODEL_GUEST_NAME}"
    NAME="${NAME:-$CONTAINER}"
    echo -e "${YL}Could not read hostname for LXC $CONTAINER; using ${NAME} as display name and continuing${CL}"
  fi
  NAME=$(printf '%s' "$NAME" | tr '\n' ' ' | sed 's/[[:space:]]\+$//')
  if ! GUEST_INTERNET_PREFLIGHT_RETRY GUEST_INTERNET_PREFLIGHT_PCT "$CONTAINER"; then
    GUEST_CONNECTIVITY_FAILURE LXC "$CONTAINER" "Internet connectivity check failed for LXC $CONTAINER" pct
    return $?
  fi
  if OS_RELEASE=$(RUN_PCT_COMMAND "$CONTAINER" sh -c 'cat /etc/os-release' 2>/dev/null); then
    OS_RELEASE_ID=$(printf '%s\n' "$OS_RELEASE" | awk -F= '/^ID=/{gsub(/^"|"$/, "", $2); print tolower($2); exit}')
    OS_VERSION=$(printf '%s\n' "$OS_RELEASE" | awk -F= '/^VERSION_ID=/{gsub(/^"|"$/, "", $2); print $2; exit}')
    OS_RELEASE_PRETTY=$(printf '%s\n' "$OS_RELEASE" | awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/, "", $2); print $2; exit}')
    [[ -n "$OS_RELEASE_PRETTY" ]] && OS_DISPLAY="$OS_RELEASE_PRETTY"
    [[ -z "$OS_DISPLAY" && -n "$OS_RELEASE_ID" ]] && OS_DISPLAY="$OS_RELEASE_ID"
  fi
  if [[ "$OS" =~ ubuntu ]] || [[ "$OS" =~ debian ]] || [[ "$OS" =~ devuan ]]; then
    local apt_count_command
    if ! apt_count_command=$(APT_COUNT_REMOTE_COMMAND); then
      CHECK_CONTAINER_FAILURE "APT count helper is unavailable for LXC $CONTAINER"
      return
    fi
    apt_error_file="$CHECK_TEMP_DIR/apt-count.stderr"
    : > "$apt_error_file"
    if APT_OUTPUT=$(RUN_PCT_COMMAND "$CONTAINER" bash -c "$apt_count_command" 2>"$apt_error_file"); then
      :
    else
      apt_count_rc=$?
      apt_error_output=$(<"$apt_error_file")
      apt_error_phase=$(sed -n 's/^UU_PACKAGE_CHECK_FAILURE phase=\([a-z-]*\) rc=[0-9][0-9]*$/\1/p' "$apt_error_file" | head -n 1)
      apt_error_rc=$(sed -n 's/^UU_PACKAGE_CHECK_FAILURE phase=[a-z-]* rc=\([0-9][0-9]*\)$/\1/p' "$apt_error_file" | head -n 1)
      [[ "$apt_error_rc" =~ ^[0-9]+$ ]] || apt_error_rc=$apt_count_rc
      case "$apt_error_phase" in
        apt-index-refresh)
          apt_error_code=APT_INDEX_REFRESH_FAILED
          apt_failure_message="APT package index refresh failed for LXC $CONTAINER (exit code $apt_error_rc)"
          ;;
        package-count)
          apt_error_code=APT_COUNT_HELPER_FAILED
          apt_failure_message="APT package counting failed for LXC $CONTAINER (exit code $apt_error_rc)"
          ;;
        *)
          apt_error_code=APT_COUNT_COMMAND_FAILED
          apt_failure_message="APT package check command failed for LXC $CONTAINER (exit code $apt_error_rc)"
          ;;
      esac
      CHECK_CONTAINER_FAILURE "$apt_failure_message" "$apt_error_code" "$apt_error_rc"
      if [[ "${DEBUG:-false}" == true && -n "$apt_error_output" ]]; then
        printf 'APT package-check diagnostic target=lxc:%s command_exit_code=%s\n' \
          "$CONTAINER" "$apt_count_rc" >&2
        printf '%s\n' "$apt_error_output" | sed -E \
          -e 's#([[:alpha:]][[:alnum:].+-]*://)[^/@[:space:]]+@#\1[REDACTED]@#g' >&2
      fi
      return 1
    fi
    if PARSE_APT_UPDATE_COUNTS "$APT_OUTPUT"; then
      :
    else
      apt_parse_rc=$?
      CHECK_CONTAINER_FAILURE "APT update count output is invalid for LXC $CONTAINER (parser exit code $apt_parse_rc)" \
        APT_COUNT_OUTPUT_INVALID "$apt_parse_rc"
      if [[ "${DEBUG:-false}" == true ]]; then
        printf 'APT count output rejected for LXC %s (parser exit code %s): %s\n' \
          "$CONTAINER" "$apt_parse_rc" "$APT_OUTPUT" >&2
      fi
      return 1
    fi
    CONTAINER_NORMAL_UPDATES=$NORMAL_APT_UPDATES
    CONTAINER_SECURITY_UPDATES=$SECURITY_APT_UPDATES
    if [[ "$SECURITY_APT_UPDATES" -gt 0 ]]; then SECURITY_UPDATES_AVALABLE=true; fi
    CONTAINER_UPDATES=$((SECURITY_APT_UPDATES + NORMAL_APT_UPDATES))
    if [[ "$SECURITY_APT_UPDATES" -gt 0 || "$NORMAL_APT_UPDATES" != 0 ]]; then
      echo -e "${GN}LXC ${BL}$CONTAINER${CL} : ${GN}$NAME${CL}"
    fi
    if [[ "$SECURITY_APT_UPDATES" -gt 0 || "$NORMAL_APT_UPDATES" -gt 0 ]]; then
      PRINT_UPDATE_SPLIT "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES"
    fi
  elif [[ "$OS" =~ fedora ]]; then
    local rpm_count_command rpm_count_result
    if ! rpm_count_command=$(RPM_COUNT_REMOTE_COMMAND); then
      CHECK_CONTAINER_FAILURE "RPM count helper is unavailable for LXC $CONTAINER"
      return
    fi
    if ! rpm_count_result=$(RUN_PCT_COMMAND "$CONTAINER" bash -c "$rpm_count_command"); then
      CHECK_CONTAINER_FAILURE "Could not determine RPM update counts for LXC $CONTAINER"
      return
    fi
    if ! PARSE_RPM_UPDATE_COUNTS "$rpm_count_result"; then
      CHECK_CONTAINER_FAILURE "RPM update count metadata is unavailable for LXC $CONTAINER"
      return
    fi
    CONTAINER_UPDATES=$RPM_COUNTS_TOTAL
    CONTAINER_NORMAL_UPDATES=null
    CONTAINER_SECURITY_UPDATES=null
    if [[ "$CONTAINER_UPDATES" -gt 0 ]]; then
      echo -e "${GN}LXC ${BL}$CONTAINER${CL} : ${GN}$NAME${CL}"
      PRINT_UPDATE_TOTAL "$CONTAINER_UPDATES"
    fi
  elif [[ "$OS" =~ archlinux ]]; then
    local package_count_command package_count_result
    if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND pacman); then
      CHECK_CONTAINER_FAILURE "Pacman count helper is unavailable for LXC $CONTAINER"
      return
    fi
    if ! package_count_result=$(RUN_PCT_COMMAND "$CONTAINER" sh -c "$package_count_command"); then
      CHECK_CONTAINER_FAILURE "Could not determine Pacman update counts for LXC $CONTAINER"
      return
    fi
    if ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
      CHECK_CONTAINER_FAILURE "Pacman update count metadata is unavailable for LXC $CONTAINER"
      return
    fi
    CONTAINER_UPDATES=$PACKAGE_COUNTS_TOTAL
    CONTAINER_NORMAL_UPDATES=null
    CONTAINER_SECURITY_UPDATES=null
    if [[ "$CONTAINER_UPDATES" -gt 0 ]]; then
      echo -e "${GN}LXC ${BL}$CONTAINER${CL} : ${GN}$NAME${CL}"
      PRINT_UPDATE_TOTAL "$CONTAINER_UPDATES"
    fi
  elif [[ "$OS" =~ alpine ]]; then
    local package_count_command package_count_result
    # Preserve the existing Alpine check policy: apk refreshes its local
    # index before the read-only structured query.
    if [[ "${UU_APK_INDEX_ALREADY_REFRESHED:-false}" != true ]] &&
      ! RUN_PCT_COMMAND "$CONTAINER" ash -c "apk update"; then
      CHECK_CONTAINER_FAILURE "apk update failed for LXC $CONTAINER"
      return
    fi
    if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND apk); then
      CHECK_CONTAINER_FAILURE "APK count helper is unavailable for LXC $CONTAINER"
      return
    fi
    if ! package_count_result=$(RUN_PCT_COMMAND "$CONTAINER" sh -c "$package_count_command"); then
      CHECK_CONTAINER_FAILURE "Could not determine APK update counts for LXC $CONTAINER"
      return
    fi
    if ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
      CHECK_CONTAINER_FAILURE "APK update count metadata is unavailable for LXC $CONTAINER"
      return
    fi
    CONTAINER_UPDATES=$PACKAGE_COUNTS_TOTAL
    CONTAINER_NORMAL_UPDATES=null
    CONTAINER_SECURITY_UPDATES=null
    if [[ "$CONTAINER_UPDATES" -gt 0 ]]; then
      echo -e "${GN}LXC ${BL}$CONTAINER${CL} : ${GN}$NAME${CL}"
      PRINT_UPDATE_TOTAL "$CONTAINER_UPDATES"
    fi
  else
    local rpm_count_command rpm_count_result
    if ! rpm_count_command=$(RPM_COUNT_REMOTE_COMMAND); then
      CHECK_CONTAINER_FAILURE "RPM count helper is unavailable for LXC $CONTAINER"
      return
    fi
    if ! rpm_count_result=$(RUN_PCT_COMMAND "$CONTAINER" bash -c "$rpm_count_command"); then
      CHECK_CONTAINER_FAILURE "Could not determine RPM update counts for LXC $CONTAINER"
      return
    fi
    if ! PARSE_RPM_UPDATE_COUNTS "$rpm_count_result"; then
      CHECK_CONTAINER_FAILURE "RPM update count metadata is unavailable for LXC $CONTAINER"
      return
    fi
    CONTAINER_UPDATES=$RPM_COUNTS_TOTAL
    CONTAINER_NORMAL_UPDATES=null
    CONTAINER_SECURITY_UPDATES=null
    if [[ "$CONTAINER_UPDATES" -gt 0 ]]; then
      echo -e "${GN}LXC ${BL}$CONTAINER${CL} : ${GN}$NAME${CL}"
      PRINT_UPDATE_TOTAL "$CONTAINER_UPDATES"
    fi
  fi
  [[ "$CONTAINER_UPDATES" -gt 0 ]] && CONTAINER_STATUS=updates_available
  STATUS_MODEL_RECORD "$CONTAINER" lxc pct true "$OS_DISPLAY" "${OS,,}" "$CONTAINER_UPDATES" "$CONTAINER_REBOOT" "$CONTAINER_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" "$CONTAINER_NORMAL_UPDATES" "$CONTAINER_SECURITY_UPDATES" "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
}

# Single-target checks use the same lifecycle contract as check-all.  This is
# also executed on the owner node by the remote-check wrapper, so every pct
# command below runs in the correct Proxmox context.
CHECK_GUEST_LIFECYCLE_SSH_PROBE() {
  local target="$1" script="$2" profile="$LOCAL_FILES/VMs/$1" ip="" user=root port=22 state=3 quoted
  if [[ -f "$profile" ]]; then
    ip=$(awk -F'"' '/^IP=/ {print $2; exit}' "$profile")
    user=$(awk -F'"' '/^USER=/ {print $2; exit}' "$profile")
    port=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2; exit}' "$profile")
    user="${user:-root}"; port="${port:-22}"
  fi
  if declare -F INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
    if INTERNAL_SSH_TARGET_STATE vm "$target"; then state=0; else state=$?; fi
    case "$state" in 0|3) ;; 1) return 3 ;; *) return 2 ;; esac
  fi
  if [[ "$state" == 0 ]]; then
    INTERNAL_SSH_RESOLVE_VM "$target" "$ip" "$user" "$port" || return 2
    [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 3
    ip="${INTERNAL_SSH_HOST:-$ip}"; user="${INTERNAL_SSH_USER:-$user}"; port="${INTERNAL_SSH_PORT:-$port}"
    INTERNAL_SSH_USE_IDENTITY
  elif [[ -z "$ip" ]]; then
    return 3
  elif declare -F INTERNAL_SSH_RESOLVE_VM >/dev/null 2>&1; then
    INTERNAL_SSH_RESOLVE_VM "$target" "$ip" "$user" "$port" || return 2
    [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 3
    ip="${INTERNAL_SSH_HOST:-$ip}"; user="${INTERNAL_SSH_USER:-$user}"; port="${INTERNAL_SSH_PORT:-$port}"
    INTERNAL_SSH_USE_IDENTITY
  fi
  declare -F UU_SHELL_QUOTE_POSIX >/dev/null 2>&1 || return 78
  quoted=$(UU_SHELL_QUOTE_POSIX "$script") || return 78
  RUN_SSH_COMMAND "$ip" "$port" "$user" "sh -c $quoted"
}

CHECK_GUEST_LIFECYCLE_PROBE() {
  local kind="$1" target="$2" required_transport="${3:-auto}" output rc=44 marker transport
  if output=$(PROXMOX_GUEST_LIFECYCLE_PROBE "$kind" "$target" "$required_transport"); then
    rc=0
  else
    rc=$?
  fi
  [[ "$rc" == 0 ]] || { printf '%s\n' "$output"; return "$rc"; }
  marker=$(awk -F'|' '/^UU_GUEST_READY\|(systemd|linux-non-systemd|freebsd|windows)\|/ {value=$3} END {print value}' <<< "$output")
  transport=$(awk -F'|' '/^UU_GUEST_TRANSPORT\|/ {print $2; exit}' <<< "$output")
  [[ -n "$marker" ]] || { printf '%s\n' "$output"; return 44; }
  if declare -F PROXMOX_TASK_GUARD_RECONCILE >/dev/null 2>&1 &&
    [[ "${CHECK_SKIP_TASK_GUARD_RECONCILE:-false}" != true ]]; then
    if ! CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD "$kind" "$target" "$marker"; then
      printf 'UU_GUEST_PROBE_CLASS|task_guard\nUU_GUEST_TRANSPORT|%s\n%s\n' "$transport" "$output"
      return 44
    fi
  fi
  printf '%s\n' "$output"
  return 0
}

CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD() {
  local kind="$1" target="$2" marker="$3" rc=0 reason owner
  declare -F PROXMOX_TASK_GUARD_RECONCILE >/dev/null 2>&1 || return 0
  owner="${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}"
  CHECK_REMOTE_TARGET_PHASE task_guard_reconcile_start
  if PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" "" "$owner" "$marker"; then
    CHECK_REMOTE_TARGET_PHASE task_guard_reconcile_end rc=0
    return 0
  else
    rc=$?
  fi
  reason="${PROXMOX_TASK_LAST_DIAGNOSTIC:-unverified}"
  [[ "$reason" =~ ^[A-Za-z0-9_.=:-]{1,160}$ ]] || reason=unverified
  CHECK_REMOTE_TARGET_PHASE task_guard_reconcile_end "rc=$rc reason=$reason"
  printf 'PROXMOX_TASK_RECONCILIATION_REJECTED target=%s:%s reason=%s rc=%s\n' \
    "$kind" "$target" "$reason" "$rc" >&2
  return 44
}

CHECK_GUEST_LIFECYCLE_READINESS_ONLY() {
  CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE "$@"
}

CHECK_RECOVERED_TASK_ORIGINAL_STATE=unknown
CHECK_RECOVERED_TASK_BOOT_MARKER=""

# Reconcile a persisted task before a check starts, stops, or otherwise
# transitions a guest. A stopped guest is reconciled only from an exact PVE
# stopped state; a running guest must pass the same guest-readiness probe used
# before package mutation. The guard helper retains identity, UPID, operation,
# competing-task, and controller-snapshot validation. The reconciled guard's
# historical original_guest_state is not this check's lifecycle baseline.
CHECK_RECONCILE_EXISTING_TASK() {
  local kind="$1" target="$2" guard_dir="${UU_PROXMOX_TASK_GUARD_DIR:-${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/proxmox-task-guards}"
  local guard_file="$guard_dir/target-$target.json" status="" probe="" rc=0 owner status_rc=0
  CHECK_RECOVERED_TASK_ORIGINAL_STATE=unknown
  CHECK_RECOVERED_TASK_BOOT_MARKER=""
  [[ -e "$guard_file" || -L "$guard_file" ]] || return 0
  CHECK_REMOTE_TARGET_PHASE task_reconcile_pve_state_start
  case "$kind" in
    lxc) status=$(timeout 10 pct status "$target" 2>/dev/null) || { status_rc=$?; status=; } ;;
    vm) status=$(timeout 10 qm status "$target" 2>/dev/null) || { status_rc=$?; status=; } ;;
    *) return 2 ;;
  esac
  CHECK_REMOTE_TARGET_PHASE task_reconcile_pve_state_end "rc=$status_rc state=$([[ "$status" == 'status: running' ]] && printf running || [[ "$status" == 'status: stopped' ]] && printf stopped || printf unknown)"
  owner="${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}"
  CHECK_REMOTE_TARGET_PHASE task_reconcile_guard_start
  case "$status" in
    'status: stopped')
      PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" "" "$owner" stopped || {
        CHECK_REMOTE_TARGET_PHASE task_reconcile_guard_end "rc=44 reason=${PROXMOX_TASK_LAST_DIAGNOSTIC:-unverified}"
        printf 'PROXMOX_TASK_RECONCILIATION_REJECTED target=%s:%s reason=%s\n' \
          "$kind" "$target" "${PROXMOX_TASK_LAST_DIAGNOSTIC:-guest_stopped_state_unverified}" >&2
        return 44
      }
      CHECK_RECOVERED_TASK_BOOT_MARKER=stopped
      ;;
    'status: running')
      probe=$(PROXMOX_GUEST_WAIT_READY CHECK_GUEST_LIFECYCLE_READINESS_ONLY "$kind" "$target") || {
        rc=$?
        CHECK_REMOTE_TARGET_PHASE task_reconcile_readiness_end "rc=$rc reason=unverified"
        printf 'PROXMOX_TASK_RECONCILIATION_REJECTED target=%s:%s reason=guest_readiness_unverified rc=%s\n' \
          "$kind" "$target" "$rc" >&2
        return "$rc"
      }
      CHECK_RECOVERED_TASK_BOOT_MARKER="${probe##*|}"
      CHECK_REMOTE_TARGET_PHASE task_reconcile_guard_marker_ready
      PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" "" "$owner" \
        "$CHECK_RECOVERED_TASK_BOOT_MARKER" || {
        CHECK_REMOTE_TARGET_PHASE task_reconcile_guard_end "rc=44 reason=${PROXMOX_TASK_LAST_DIAGNOSTIC:-unverified}"
        printf 'PROXMOX_TASK_RECONCILIATION_REJECTED target=%s:%s reason=%s\n' \
          "$kind" "$target" "${PROXMOX_TASK_LAST_DIAGNOSTIC:-task_unverified}" >&2
        return 44
      }
      ;;
    *)
      CHECK_REMOTE_TARGET_PHASE task_reconcile_guard_end "rc=44 reason=guest_state_unverified"
      printf 'PROXMOX_TASK_RECONCILIATION_REJECTED target=%s:%s reason=guest_state_unverified\n' \
        "$kind" "$target" >&2
      return 44
      ;;
  esac
  CHECK_REMOTE_TARGET_PHASE task_reconcile_guard_end "rc=0 verb=${PROXMOX_TASK_LAST_VERB:-unknown}"
  CHECK_RECOVERED_TASK_ORIGINAL_STATE="${PROXMOX_TASK_LAST_ORIGINAL_STATE:-unknown}"
  # A completed task guard describes an earlier operation, not this check's
  # initial lifecycle state. Use the exact PVE state verified for this new
  # check in both directions: an old stopped baseline must not shut down a
  # guest that is running now, and an old running baseline must not prevent the
  # configured stopped-guest policy from applying. Keep the historical guard
  # record unchanged; task recovery and all identity/quiescence gates above
  # remain in force.
  case "$status" in
    'status: running') CHECK_RECOVERED_TASK_ORIGINAL_STATE=running ;;
    'status: stopped') CHECK_RECOVERED_TASK_ORIGINAL_STATE=stopped ;;
  esac
  return 0
}

CHECK_RESTORE_STOPPED_GUEST() {
  local kind="$1" target="$2" expected_marker="$3" observed state attempt probe_rc=0
  [[ -n "$expected_marker" ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=restore_boot_marker_missing
    return 44
  }
  # Readiness is retried, but persistent task reconciliation is a separate
  # one-shot safety decision. Do not retry a deterministic guard rejection as
  # though it were a transient QGA/guest readiness failure.
  if observed=$(PROXMOX_GUEST_WAIT_READY CHECK_GUEST_LIFECYCLE_READINESS_ONLY "$kind" "$target"); then
    :
  else
    probe_rc=$?
    PROXMOX_TASK_LAST_DIAGNOSTIC="restore_readiness_probe_failed:rc=$probe_rc"
    return "$probe_rc"
  fi
  [[ "${observed##*|}" == "$expected_marker" ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=restore_boot_identity_changed
    return 41
  }
  CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD "$kind" "$target" "${observed##*|}" || {
    PROXMOX_TASK_LAST_DIAGNOSTIC="restore_task_guard_unverified:${PROXMOX_TASK_LAST_DIAGNOSTIC:-unverified}"
    return 44
  }
  if [[ "$kind" == lxc ]]; then
    RUN_PROXMOX_COMMAND pct shutdown "$target" --timeout 60 || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=restore_shutdown_task_failed
      return 1
    }
    for attempt in {1..12}; do
      state=$(timeout 10 pct status "$target" 2>/dev/null) || {
        PROXMOX_TASK_LAST_DIAGNOSTIC=restore_guest_state_query_failed
        return 1
      }
      if [[ "$state" == 'status: stopped' ]]; then
        PROXMOX_TASK_GUARD_RECONCILE lxc "$target" \
          "" \
          "${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}" stopped || return 44
        return 0
      fi
      [[ "$state" == 'status: running' ]] || {
        PROXMOX_TASK_LAST_DIAGNOSTIC=restore_guest_state_unexpected
        return 1
      }
      sleep 5
    done
    PROXMOX_TASK_LAST_DIAGNOSTIC=restore_shutdown_timeout
  else
    RUN_PROXMOX_COMMAND qm shutdown "$target" --timeout 60 || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=restore_shutdown_task_failed
      return 1
    }
    for attempt in {1..12}; do
      state=$(timeout 10 qm status "$target" 2>/dev/null) || {
        PROXMOX_TASK_LAST_DIAGNOSTIC=restore_guest_state_query_failed
        return 1
      }
      if [[ "$state" == 'status: stopped' ]]; then
        PROXMOX_TASK_GUARD_RECONCILE vm "$target" \
          "" \
          "${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}" stopped || return 44
        return 0
      fi
      [[ "$state" == 'status: running' ]] || {
        PROXMOX_TASK_LAST_DIAGNOSTIC=restore_guest_state_unexpected
        return 1
      }
      sleep 5
    done
    PROXMOX_TASK_LAST_DIAGNOSTIC=restore_shutdown_timeout
  fi
  return 1
}

CHECK_RECORD_LIFECYCLE_FAILURE() {
  local kind="$1" target="$2" message="$3" transport=pct
  [[ "$kind" != vm ]] || transport=qga
  CHECK_FAILURE=1
  STATUS_MODEL_RECORD "$target" "$kind" "$transport" true "" "" "null" "null" \
    error LIFECYCLE_RESTORE_FAILED "$message" "${STATUS_MODEL_NODE:-$HOSTNAME}" "${STATUS_MODEL_GUEST_NAME:-$target}"
  printf '⚠ %s\n' "$message" >&2
  return 1
}

CHECK_SINGLE_CONTAINER () {
  local target="$1" status check_rc=0 lifecycle_failure=0 lifecycle_message resolved_guest_name
  local lifecycle_probe lifecycle_marker="" restore_stopped=false should_start=false
  CONTAINER="$target"
  STATUS_MODEL_GUEST_NAME="$target"
  if declare -f cluster_target_guest_name >/dev/null 2>&1; then
    resolved_guest_name=$(cluster_target_guest_name "$target" 2>/dev/null || true)
    [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
  fi
  if CHECK_PROXMOX_GUEST_PREFLIGHT lxc "$target"; then return 0; fi
  if declare -f STATUS_MODEL_CAPTURE_TARGET_GENERATION >/dev/null 2>&1; then
    STATUS_MODEL_CAPTURE_TARGET_GENERATION "$target" || true
  fi
  if declare -f API_CHECK_TARGET_IDENTITY_GUARD >/dev/null 2>&1 &&
    ! API_CHECK_TARGET_IDENTITY_GUARD "$target" lxc; then
    STATUS_MODEL_RECORD "$target" lxc pct false "" "" "null" "null" \
      error API_TARGET_IDENTITY_MISMATCH "The current LXC identity could not be verified before the API check" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 46
  fi
  if ! status=$(timeout 10 pct status "$target" 2>/dev/null); then
    CHECK_CONTAINER_FAILURE "Could not read status for LXC $target"
    return 1
  fi
  if ! CHECK_RECONCILE_EXISTING_TASK lxc "$target"; then
    CHECK_RECORD_LIFECYCLE_FAILURE lxc "$target" \
      "Could not reconcile the previous Proxmox task for LXC $target (${PROXMOX_TASK_LAST_DIAGNOSTIC:-guest_state_unverified})"
    return 44
  fi
  if [[ "$status" == "status: stopped" ]]; then
    should_start=false
    [[ "$STOPPED" == true || "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == running ]] && should_start=true
    if [[ "${INITIAL_INVENTORY:-false}" == true ||
          ( "$should_start" != true && "${UU_EXPLICIT_TARGET_CHECK:-false}" != true ) ]]; then
      local stopped_message="LXC $target is stopped; configured check does not start it"
      if [[ "${INITIAL_INVENTORY:-false}" == true ]]; then
        stopped_message="LXC $target is stopped; initial inventory did not start it"
      fi
      STATUS_MODEL_RECORD "$target" lxc pct false "" "" "null" "null" \
        not_checked STOPPED_READ_ONLY "$stopped_message" \
        "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 0
    fi
    if ! RUN_PROXMOX_CAPTURE pct start "$target"; then
      CHECK_CONTAINER_FAILURE "Could not start LXC $target for check"
      return 1
    fi
    restore_stopped=true
    [[ "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == running ]] && restore_stopped=false
    if lifecycle_probe=$(PROXMOX_GUEST_WAIT_READY CHECK_GUEST_LIFECYCLE_READINESS_ONLY lxc "$target"); then
      lifecycle_marker="${lifecycle_probe##*|}"
      if CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD lxc "$target" "$lifecycle_marker"; then
        CHECK_CONTAINER "$target" || check_rc=$?
      else
        lifecycle_failure=1
        lifecycle_message="LXC $target task state could not be verified after start; package check was skipped (${PROXMOX_TASK_LAST_DIAGNOSTIC:-task_unverified})"
      fi
    else
      lifecycle_failure=1
      lifecycle_message="LXC $target did not reach a verified operational state; no package check or lifecycle restore was attempted"
    fi
    if [[ "$lifecycle_failure" == 0 && "$restore_stopped" == true ]] &&
      ! CHECK_RESTORE_STOPPED_GUEST lxc "$target" "$lifecycle_marker"; then
      lifecycle_failure=1
      lifecycle_message="LXC $target changed lifecycle or could not be safely restored to stopped state; no forced stop was attempted (${PROXMOX_TASK_LAST_DIAGNOSTIC:-restore_unverified})"
    fi
    if [[ "$lifecycle_failure" -ne 0 ]]; then
      STATUS_MODEL_GUEST_NAME="$target"
      if declare -f cluster_target_guest_name >/dev/null 2>&1; then
        resolved_guest_name=$(cluster_target_guest_name "$target" 2>/dev/null || true)
        [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
      fi
      CHECK_RECORD_LIFECYCLE_FAILURE lxc "$target" "$lifecycle_message"
      return 1
    fi
    return "$check_rc"
  fi
  if [[ "$status" == "status: running" ]]; then
    if [[ "${UU_EXPLICIT_TARGET_CHECK:-false}" != true && "$RUNNING" != true &&
      "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" != stopped ]]; then
      STATUS_MODEL_GUEST_NAME="$target"
      if declare -f cluster_target_guest_name >/dev/null 2>&1; then
        resolved_guest_name=$(cluster_target_guest_name "$target" 2>/dev/null || true)
        [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
      fi
      STATUS_MODEL_RECORD "$target" lxc pct false "" "" "null" "null" \
        not_checked RUNNING_DISABLED "LXC $target is running; configured check does not check it" \
        "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 0
    fi
    lifecycle_marker="$CHECK_RECOVERED_TASK_BOOT_MARKER"
    CHECK_CONTAINER "$target" || check_rc=$?
    if [[ "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == stopped && -n "$lifecycle_marker" ]] &&
      ! CHECK_RESTORE_STOPPED_GUEST lxc "$target" "$lifecycle_marker"; then
      CHECK_RECORD_LIFECYCLE_FAILURE lxc "$target" \
        "LXC $target could not be safely restored to its previously stopped state"
      return 1
    fi
    return "$check_rc"
  fi
  CHECK_CONTAINER_FAILURE "Unsupported LXC state for $target: $status"
  return 1
}

## VM ##
# VM Check Start
VM_CHECK_START () {
  USE_INTERNAL_TARGET_SELECTION="${USE_INTERNAL_TARGET_SELECTION:-false}"
  local resolved_guest_name
  # Get the list of VMs
  VMS=$(qm list | tail -n +2 | cut -c -10)
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && declare -f TARGET_SELECTION_ALLOWS >/dev/null 2>&1; then
    UU_FILTER_SCOPE=check UU_FILTER_ELIGIBLE_IDS="$VMS" export UU_FILTER_SCOPE UU_FILTER_ELIGIBLE_IDS
  fi
  # Loop through VMs
  for VM in $VMS; do
    local vm_has_internal_ssh=false vm_internal_ssh_state=3
    if declare -f INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
      if INTERNAL_SSH_TARGET_STATE vm "$VM"; then
        vm_internal_ssh_state=0
      else
        vm_internal_ssh_state=$?
      fi
      if [[ "$vm_internal_ssh_state" -eq 0 || "$vm_internal_ssh_state" -eq 2 ]]; then
        vm_has_internal_ssh=true
      fi
    fi
    # Resolve the current Proxmox name independently for every VM.  A numeric
    # ID is the safe fallback when inventory metadata is unavailable.
    resolved_guest_name=""
    STATUS_MODEL_GUEST_NAME="$VM"
    if declare -f cluster_target_guest_name >/dev/null 2>&1; then
      resolved_guest_name=$(cluster_target_guest_name "$VM" 2>/dev/null || true)
      [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
    fi
    REBOOT_REQUIRED=false
    SSH_START_DELAY_TIME=$(SANITIZE_NUMBER "${VM_START_DELAY:-45}")
    SSH_START_DELAY_TIME=${SSH_START_DELAY_TIME:-45}
    # Apply scope filters before transport handling.  A target without a
    # supported guest transport is still part of the selected inventory and
    # receives a neutral record, while excluded targets remain untouched.
    if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]] && ! TARGET_SELECTION_ALLOWS check "$VM" "$VMS"; then
      continue
    elif guest_id_matches "$EXCLUDED" "$VM"; then
      continue
    elif [[ "$ONLY" != "" ]] && ! guest_id_matches "$ONLY" "$VM"; then
      continue
    elif CHECK_PROXMOX_GUEST_PREFLIGHT vm "$VM"; then
      :
    fi
    [[ "${PROXMOX_GUEST_TEMPLATE_STATE:-normal}" == normal ]] || continue
    # Check if a read-only guest transport is available.
    if QGA_CONFIG_ENABLED "$VM" ||
      [[ -f $LOCAL_FILES/VMs/"$VM" ]] || [[ "$vm_has_internal_ssh" == true ]]; then
      PRE_OS=$(qm config "$VM" | grep 'ostype:' | sed 's/ostype:\s*//')
      CHECK_VM_LIFECYCLE "$VM"
    else
      # Do not probe, start, resume, or otherwise access a guest when neither
      # QGA nor an approved SSH transport exists.  The Proxmox state itself is
      # inventory metadata and lets the API distinguish stopped/paused guests.
      if ! STATUS=$(timeout 10 qm status "$VM" 2>/dev/null); then
        STATUS_MODEL_RECORD "$VM" vm none false "" "" "null" "null" error PROXMOX_STATUS_UNAVAILABLE \
          "Could not read state for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        continue
      fi
      if [[ "$STATUS" == "status: stopped" ]]; then
        STATUS_MODEL_RECORD "$VM" vm none false "" "" "null" "null" not_checked STOPPED_READ_ONLY \
          "VM $VM is stopped; no supported read-only transport is configured" \
          "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      elif [[ "$STATUS" == "status: paused" ]]; then
        STATUS_MODEL_RECORD "$VM" vm none false "" "" "null" "null" not_checked PAUSED_READ_ONLY \
          "VM $VM is paused; no supported read-only transport is configured" \
          "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      else
        if [[ "$STATUS" == "status: running" ]]; then
          if [[ "${UU_EXPLICIT_TARGET_CHECK:-false}" != true && "$RUNNING_VM" != true ]]; then
            STATUS_MODEL_RECORD "$VM" vm none false "" "" "null" "null" not_checked RUNNING_DISABLED \
              "VM $VM is running; configured check does not check it" \
              "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
          else
            STATUS_MODEL_RECORD "$VM" vm none false "" "" "null" "null" not_checked NO_SUPPORTED_TRANSPORT \
              "VM $VM has no supported read-only transport; package check was skipped" \
              "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
          fi
        else
          STATUS_MODEL_RECORD "$VM" vm none false "" "" "null" "null" error CHECK_STATE \
            "Unsupported VM state for VM $VM: $STATUS" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        fi
      fi
    fi
  done
}

# Apply the same lifecycle policy to Check-All and explicit single-VM checks.
# The original state is read before any mutation and restoration is attempted
# independently of the check result.
CHECK_VM_LIFECYCLE () {
  local target="$1" status check_rc=0 lifecycle_failure=0 lifecycle_message="" resolved_guest_name
  local lifecycle_probe lifecycle_marker="" paused_marker="" ssh_configured=false ssh_state=3
  local should_start=false restore_stopped=false status_rc=0
  STATUS_MODEL_GUEST_NAME="$target"
  if declare -f STATUS_MODEL_CAPTURE_TARGET_GENERATION >/dev/null 2>&1; then
    STATUS_MODEL_CAPTURE_TARGET_GENERATION "$target" || true
  fi
  if [[ ! "$target" =~ ^[0-9]+$ ]]; then
    printf 'Cannot check VM: missing or invalid VMID\n' >&2
    return 2
  fi
  if declare -f cluster_target_guest_name >/dev/null 2>&1; then
    resolved_guest_name=$(cluster_target_guest_name "$target" 2>/dev/null || true)
    [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
  fi
  if CHECK_PROXMOX_GUEST_PREFLIGHT vm "$target"; then return 0; fi
  if declare -f API_CHECK_TARGET_IDENTITY_GUARD >/dev/null 2>&1 &&
    ! API_CHECK_TARGET_IDENTITY_GUARD "$target" vm; then
    STATUS_MODEL_RECORD "$target" vm qga false "" "" "null" "null" \
      error API_TARGET_IDENTITY_MISMATCH "The current VM identity could not be verified before the API check" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 46
  fi
  SSH_START_DELAY_TIME=$(SANITIZE_NUMBER "${VM_START_DELAY:-45}")
  SSH_START_DELAY_TIME=${SSH_START_DELAY_TIME:-45}
  VM="$target"
  CHECK_REMOTE_TARGET_PHASE guest_state_query_start
  STATUS=$(qm status "$VM") || status_rc=$?
  CHECK_REMOTE_TARGET_PHASE guest_state_query_end "rc=$status_rc state=$([[ "$STATUS" == 'status: running' ]] && printf running || [[ "$STATUS" == 'status: stopped' ]] && printf stopped || printf unknown)"
  if [[ -f "$LOCAL_FILES/VMs/$VM" ]]; then
    IP=$(awk -F'"' '/^IP=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    USER=$(awk -F'"' '/^USER=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    USER="${USER:-root}"
    SSH_VM_PORT=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    SSH_VM_PORT="${SSH_VM_PORT:-22}"
    SSH_START_DELAY_TIME=$(awk -F'"' '/^SSH_START_DELAY_TIME=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    SSH_START_DELAY_TIME=$(SANITIZE_NUMBER "$SSH_START_DELAY_TIME")
    SSH_START_DELAY_TIME="${SSH_START_DELAY_TIME:-$VM_START_DELAY}"
  fi
  CHECK_REMOTE_TARGET_PHASE task_reconcile_start
  if CHECK_RECONCILE_EXISTING_TASK vm "$VM"; then
    CHECK_REMOTE_TARGET_PHASE task_reconcile_end "rc=0 baseline=${CHECK_RECOVERED_TASK_ORIGINAL_STATE:-unknown}"
  else
    local reconcile_rc=$?
    CHECK_REMOTE_TARGET_PHASE task_reconcile_end "rc=$reconcile_rc reason=${PROXMOX_TASK_LAST_DIAGNOSTIC:-unverified}"
    STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" error \
      PROXMOX_TASK_RECONCILIATION_UNVERIFIED \
      "Could not reconcile the previous Proxmox task for VM $VM (${PROXMOX_TASK_LAST_DIAGNOSTIC:-guest_state_unverified})" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 44
  fi
  if [[ "$STATUS" == "status: stopped" && "${INITIAL_INVENTORY:-false}" == true ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" not_checked STOPPED_READ_ONLY "VM $VM is stopped; initial inventory did not start it" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 0
  fi
  if [[ "$STATUS" == "status: paused" && "${INITIAL_INVENTORY:-false}" == true ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" not_checked PAUSED_READ_ONLY "VM $VM is paused; initial inventory did not resume it" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 0
  fi
  if [[ "$STATUS" == "status: stopped" ]]; then
    should_start=false
    [[ "$STOPPED_VM" == true || "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == running ]] && should_start=true
    if [[ "$should_start" != true ]]; then
      CHECK_REMOTE_TARGET_PHASE check_skipped reason=stopped_policy
      STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" not_checked STOPPED_READ_ONLY "VM $VM is stopped; configured check does not start stopped VMs" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 0
    fi
    if [[ $(qm config "$VM" | grep 'lock:' | sed 's/lock:\s*//') == "suspend" ]]; then
      echo -e "${OR}skip suspend VM${CL}"
      return 0
    fi
    CHECK_REMOTE_TARGET_PHASE guest_start_task_start
    if RUN_PROXMOX_COMMAND qm start "$VM"; then
      CHECK_REMOTE_TARGET_PHASE guest_start_task_end rc=0
    else
      local start_rc=$?
      CHECK_REMOTE_TARGET_PHASE guest_start_task_end "rc=$start_rc reason=task_failed"
      STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" error LIFECYCLE_START_FAILED "Could not start VM $VM for check" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 1
    fi
    restore_stopped=true
    [[ "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == running ]] && restore_stopped=false
    [[ -f "$LOCAL_FILES/VMs/$VM" ]] && ssh_configured=true
    if declare -F INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
      if INTERNAL_SSH_TARGET_STATE vm "$VM"; then
        ssh_state=0; ssh_configured=true
      else
        ssh_state=$?
        case "$ssh_state" in 1) ssh_configured=false ;; 3) ;; *) lifecycle_failure=1; lifecycle_message="Internal SSH identity for VM $VM could not be verified" ;; esac
      fi
    fi
    if [[ "$lifecycle_failure" == 1 ]]; then
      check_rc=1
    elif [[ "$ssh_configured" == true ]]; then
      sleep "$SSH_START_DELAY_TIME"
      CHECK_REMOTE_TARGET_PHASE guest_readiness_probe_start transport=ssh
      if lifecycle_probe=$(PROXMOX_GUEST_WAIT_READY CHECK_GUEST_LIFECYCLE_READINESS_ONLY vm "$VM"); then
        CHECK_REMOTE_TARGET_PHASE guest_readiness_probe_end rc=0
        lifecycle_marker="${lifecycle_probe##*|}"
        if CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD vm "$VM" "$lifecycle_marker"; then
          CHECK_REMOTE_TARGET_PHASE check_vm_start
          CHECK_VM "$VM" || check_rc=$?
          CHECK_REMOTE_TARGET_PHASE check_vm_end "rc=$check_rc"
        else
          lifecycle_failure=1
          lifecycle_message="VM $VM task state could not be verified after start; package check was skipped (${PROXMOX_TASK_LAST_DIAGNOSTIC:-task_unverified})"
        fi
      else
        local readiness_rc=$?
        CHECK_REMOTE_TARGET_PHASE guest_readiness_probe_end "rc=$readiness_rc reason=unverified"
        lifecycle_failure=1
        lifecycle_message="VM $VM did not reach a verified operational state after start; package check was skipped"
      fi
    elif WAIT_FOR_QGA; then
      CHECK_REMOTE_TARGET_PHASE guest_readiness_probe_start transport=qga
      if lifecycle_probe=$(PROXMOX_GUEST_WAIT_READY CHECK_GUEST_LIFECYCLE_READINESS_ONLY vm "$VM"); then
        CHECK_REMOTE_TARGET_PHASE guest_readiness_probe_end rc=0
        lifecycle_marker="${lifecycle_probe##*|}"
        if CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD vm "$VM" "$lifecycle_marker"; then
          CHECK_REMOTE_TARGET_PHASE check_vm_start
          CHECK_VM "$VM" || check_rc=$?
          CHECK_REMOTE_TARGET_PHASE check_vm_end "rc=$check_rc"
        else
          lifecycle_failure=1
          lifecycle_message="VM $VM task state could not be verified after start; package check was skipped (${PROXMOX_TASK_LAST_DIAGNOSTIC:-task_unverified})"
        fi
      else
        local readiness_rc=$?
        CHECK_REMOTE_TARGET_PHASE guest_readiness_probe_end "rc=$readiness_rc reason=unverified"
        lifecycle_failure=1
        lifecycle_message="VM $VM did not reach a verified operational state after start; package check was skipped"
      fi
    else
      echo -e "${RD}Skipping VM $VM because QEMU Guest Agent is not ready${CL}"
      STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" offline QGA_NOT_READY "QEMU Guest Agent was not ready"
      check_rc=1
      lifecycle_failure=1
      lifecycle_message="VM $VM readiness was not verified after start; it was not shut down by the check"
    fi
    if [[ "$lifecycle_failure" == 0 && "$restore_stopped" == true ]]; then
      CHECK_REMOTE_TARGET_PHASE guest_restore_start
      if CHECK_RESTORE_STOPPED_GUEST vm "$VM" "$lifecycle_marker"; then
        CHECK_REMOTE_TARGET_PHASE guest_restore_end rc=0
      else
        local restore_rc=$?
        CHECK_REMOTE_TARGET_PHASE guest_restore_end "rc=$restore_rc reason=${PROXMOX_TASK_LAST_DIAGNOSTIC:-unverified}"
        lifecycle_failure=1
        lifecycle_message="VM $VM changed lifecycle or could not be safely restored to stopped state; no forced stop was attempted"
      fi
    fi
  elif [[ "$STATUS" == "status: paused" ]]; then
    if [[ "$PAUSED_VM" != true ]]; then
      STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" not_checked PAUSED_READ_ONLY "VM $VM is paused; configured check does not resume paused VMs" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 0
    fi
    if ! RUN_PROXMOX_COMMAND qm resume "$VM"; then
      STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" error LIFECYCLE_START_FAILED "Could not resume VM $VM for check" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 1
    fi
    sleep "$SSH_START_DELAY_TIME"
    if lifecycle_probe=$(CHECK_GUEST_LIFECYCLE_PROBE vm "$VM"); then
      paused_marker="${lifecycle_probe##*|}"
      CHECK_VM "$VM" || check_rc=$?
      if lifecycle_probe=$(CHECK_GUEST_LIFECYCLE_PROBE vm "$VM") &&
        [[ "${lifecycle_probe##*|}" == "$paused_marker" ]] &&
        [[ "$(timeout 10 qm status "$VM" 2>/dev/null)" == "status: running" ]]; then
        if ! RUN_PROXMOX_COMMAND qm suspend "$VM"; then
          lifecycle_failure=1
          lifecycle_message="Could not restore paused state for VM $VM"
        elif [[ "$(timeout 10 qm status "$VM" 2>/dev/null)" != "status: paused" ]]; then
          lifecycle_failure=1
          lifecycle_message="VM $VM did not return to paused state"
        fi
      else
        lifecycle_failure=1
        lifecycle_message="VM $VM changed lifecycle or was not operational after check; it was not suspended by the check"
      fi
    else
      lifecycle_failure=1
      lifecycle_message="VM $VM did not reach a verified operational state after resume; package check was skipped"
    fi
  elif [[ "$STATUS" == "status: running" ]]; then
    if [[ "${UU_EXPLICIT_TARGET_CHECK:-false}" == true || "$RUNNING_VM" == true ||
      "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == stopped ]]; then
      VM_NOT_STOPPED=true
      CHECK_VM "$VM" || check_rc=$?
      VM_NOT_STOPPED=""
      lifecycle_marker="$CHECK_RECOVERED_TASK_BOOT_MARKER"
      if [[ "$CHECK_RECOVERED_TASK_ORIGINAL_STATE" == stopped && -n "$lifecycle_marker" ]] &&
        ! CHECK_RESTORE_STOPPED_GUEST vm "$VM" "$lifecycle_marker"; then
        lifecycle_failure=1
        lifecycle_message="VM $VM could not be safely restored to its previously stopped state (${PROXMOX_TASK_LAST_DIAGNOSTIC:-restore_unverified})"
      fi
    else
      STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" not_checked RUNNING_DISABLED "VM $VM is running; configured check does not check running VMs" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 0
    fi
  else
    STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" error CHECK_STATE "Unsupported VM state for VM $VM: $STATUS"
    return 1
  fi
  if [[ "$lifecycle_failure" -ne 0 ]]; then
    CHECK_FAILURE=1
    STATUS_MODEL_RECORD "$VM" vm qga true "" "" "null" "null" error LIFECYCLE_RESTORE_FAILED "$lifecycle_message" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi
  return "$check_rc"
}

# VM Check
CHECK_VM () {
  local IP USER SSH_VM_PORT SSH_START_DELAY_TIME ssh_profile_configured=false ssh_error ostype ssh_probe_rc=0
  local resolved_guest_name
  REBOOT_REQUIRED=false
  CHECK_SSH_FALLBACK_ERROR=""
  if [[ "$RDU" != true || -n "${1:-}" ]]; then
    VM=$1
  else
    VM=$(awk -F'"' '/^VM=/ {print $2}' "$TEMP_STATE_DIR/var")
  fi
  if CHECK_PROXMOX_GUEST_PREFLIGHT vm "$VM"; then return 0; fi
  if declare -f STATUS_MODEL_CAPTURE_TARGET_GENERATION >/dev/null 2>&1; then
    STATUS_MODEL_CAPTURE_TARGET_GENERATION "$VM" || true
  fi
  STATUS_MODEL_GUEST_NAME="$VM"
  if declare -f cluster_target_guest_name >/dev/null 2>&1; then
    resolved_guest_name=$(cluster_target_guest_name "$VM" 2>/dev/null || true)
    [[ -n "$resolved_guest_name" ]] && STATUS_MODEL_GUEST_NAME="$resolved_guest_name"
  fi
  if [[ -f "$LOCAL_FILES/VMs/$VM" ]]; then
    ssh_profile_configured=true
    IP=$(awk -F'"' '/^IP=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    USER=$(awk -F'"' '/^USER=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    USER="${USER:-root}"
    SSH_VM_PORT=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    SSH_VM_PORT="${SSH_VM_PORT:-22}"
    SSH_START_DELAY_TIME=$(awk -F'"' '/^SSH_START_DELAY_TIME=/ {print $2}' "$LOCAL_FILES/VMs/$VM")
    SSH_START_DELAY_TIME=$(SANITIZE_NUMBER "$SSH_START_DELAY_TIME")
    SSH_START_DELAY_TIME="${SSH_START_DELAY_TIME:-$VM_START_DELAY}"
  fi
  if declare -f INTERNAL_SSH_HAS_OVERRIDE >/dev/null 2>&1 &&
    INTERNAL_SSH_HAS_OVERRIDE vm "$VM"; then
    ssh_profile_configured=true
  fi
  if ! INTERNAL_SSH_RESOLVE_VM "$VM" "${IP:-}" "${USER:-root}" "${SSH_VM_PORT:-22}"; then
    local ssh_config_error="${INTERNAL_SSH_ERROR:-invalid Internal SSH configuration}"
    STATUS_MODEL_RECORD "$VM" vm ssh false "" "" "null" "null" error SSH_CONFIG_INVALID \
      "Internal SSH configuration for VM $VM is invalid: $ssh_config_error" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi
  NAME=$(qm config "$VM" | grep 'name:' | sed 's/name:\s*//')
  ostype=$(qm config "$VM" | awk '$1 == "ostype:" {print $2; exit}')
  # A stored Internal SSH entry may be deliberately disabled.  That state
  # means "do not use SSH", not "the VM check failed": continue with the
  # normal QGA path instead.
  if [[ "${INTERNAL_SSH_ENABLED:-true}" != true ]]; then
    CHECK_VM_QEMU
    return $?
  fi
  IP="${INTERNAL_SSH_HOST:-${IP:-}}"; USER="${INTERNAL_SSH_USER:-${USER:-root}}"; SSH_VM_PORT="${INTERNAL_SSH_PORT:-${SSH_VM_PORT:-22}}"
  INTERNAL_SSH_USE_IDENTITY
  if [[ -z "$IP" || -z "$USER" || -z "$SSH_VM_PORT" ]]; then
    CHECK_VM_QEMU
    return
  fi
  if [[ "$ostype" =~ ^win ]]; then
    # Windows OpenSSH normally exposes PowerShell/cmd rather than a POSIX
    # shell; use a read-only PowerShell exit probe instead of assuming `true`.
    ssh_error=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" \
      powershell.exe -NoLogo -NoProfile -NonInteractive -Command exit 2>&1) || ssh_probe_rc=$?
  else
    ssh_error=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "true" 2>&1) || ssh_probe_rc=$?
  fi
  if [[ "$ssh_probe_rc" -ne 0 ]]; then
    ssh_error=$(printf '%s' "$ssh_error" | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g' | cut -c1-300)
    # SSH_TRANSPORT remains the classification for the first failed leg;
    # the QGA fallback below decides whether the overall check can recover.
    CHECK_SSH_FALLBACK_ERROR="SSH connection failed for VM $VM${ssh_error:+: $ssh_error}"
    CHECK_VM_QEMU
    return
  fi
  # Windows uses the same SSH-first selection as every other VM.  The
  # Windows Update Agent commands are PowerShell commands, so no Linux guest
  # command is needed on this path.  QGA remains the fallback selected above
  # when the bounded SSH probe was not usable.
  if [[ "$ostype" =~ ^win ]]; then
    WINDOWS_CHECK_TRANSPORT=ssh
    WINDOWS_CHECK_SSH_HOST="$IP"
    WINDOWS_CHECK_SSH_PORT="$SSH_VM_PORT"
    WINDOWS_CHECK_SSH_USER="$USER"
    WINDOWS_CHECK_OS_NAME="Windows"
    CHECK_VM_QEMU_WINDOWS
    local windows_check_rc=$?
    unset WINDOWS_CHECK_TRANSPORT WINDOWS_CHECK_SSH_HOST WINDOWS_CHECK_SSH_PORT WINDOWS_CHECK_SSH_USER WINDOWS_CHECK_OS_NAME
    return "$windows_check_rc"
  fi
  if ! GUEST_INTERNET_PREFLIGHT_RETRY GUEST_INTERNET_PREFLIGHT_SSH "$IP" "$SSH_VM_PORT" "$USER"; then
    GUEST_CONNECTIVITY_FAILURE VM "$VM" "Internet connectivity check failed for VM $VM; package check skipped" ssh
    return $?
  fi
  OS_BASE=$(qm config "$VM" | grep ostype || true)
  if [[ "$OS_BASE" =~ l2 ]]; then
    OS=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" hostnamectl 2>/dev/null | grep System || true)
    # FreeBSD/pfSense does not provide hostnamectl.  Detect it through the
    # SSH guest instead of treating a reachable, explicitly configured SSH
    # transport as an unsupported Linux guest.  QGA-only FreeBSD remains on
    # the deliberate unsupported path in CHECK_VM_QEMU.
    SSH_UNAME=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "uname -s" 2>/dev/null || true)
    SSH_UNAME_VERSION=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "uname -v" 2>/dev/null || true)
    if [[ "$SSH_UNAME" == FreeBSD || "$SSH_UNAME_VERSION" =~ FreeBSD ]]; then
      if [[ "$SSH_UNAME_VERSION" =~ [Pp][Ff][Ss]ense ]]; then
        OS=pfSense
      else
        OS=FreeBSD
      fi
      if [[ "$SSH_UNAME_VERSION" =~ [0-9] ]]; then
        OS="${OS} / ${SSH_UNAME_VERSION}"
      fi
      local package_count_command package_count_result
      if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND pkg); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" pkg "null" "null" error PACKAGE_COUNT_UNAVAILABLE \
          "pkg count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! package_count_result=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "$package_count_command"); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" pkg "null" "null" error PACKAGE_COUNT_FAILED \
          "Could not determine pkg update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" pkg "null" "null" error PACKAGE_COUNT_INVALID \
          "pkg update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$PACKAGE_COUNTS_TOTAL
      [[ "$UPDATES" -gt 0 ]] && echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
      STATUS_MODEL_STATUS=ok
      [[ "$UPDATES" -gt 0 ]] && STATUS_MODEL_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" pkg "$UPDATES" false "$STATUS_MODEL_STATUS" "" "" \
        "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
      return 0
    fi
    if [[ ${OS,,} =~ ubuntu|mint|kali|debian|devuan ]]; then
      local apt_count_command
      if ! apt_count_command=$(APT_COUNT_REMOTE_COMMAND); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" apt "null" "null" error APT_COUNT_UNAVAILABLE \
          "APT count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! APT_OUTPUT=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "$apt_count_command"); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" apt "null" "null" error APT_COUNT_UNAVAILABLE \
          "Could not determine APT update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! PARSE_APT_UPDATE_COUNTS "$APT_OUTPUT"; then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" apt "null" "null" error APT_COUNT_UNAVAILABLE \
          "APT update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" stat /var/run/reboot-required.pkgs >/dev/null 2>&1; then
        REBOOT_REQUIRED=true
      fi
      if [[ "$SECURITY_APT_UPDATES" -gt 0 || "$NORMAL_APT_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      if [[ "$REBOOT_REQUIRED" == true ]]; then
        echo -e "${OR} Reboot required${CL}"
      fi
      if [[ "$SECURITY_APT_UPDATES" -gt 0 || "$NORMAL_APT_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]]; then
        PRINT_UPDATE_SPLIT "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES"
      fi
      # Checks only report reboot_required. Reboot execution belongs exclusively
      # to the update runtime and must never occur in this function.
    elif [[ "$OS" =~ Fedora ]]; then
      local rpm_count_command rpm_count_result
      if ! rpm_count_command=$(RPM_COUNT_REMOTE_COMMAND); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" dnf "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! rpm_count_result=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "$rpm_count_command"); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" dnf "null" "null" error RPM_COUNT_UNAVAILABLE \
          "Could not determine RPM update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! PARSE_RPM_UPDATE_COUNTS "$rpm_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" dnf "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$RPM_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
    elif [[ "$OS" =~ Arch ]]; then
      local package_count_command package_count_result
      if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND pacman) ||
        ! package_count_result=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "$package_count_command") ||
        ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" pacman "null" "null" error PACKAGE_COUNT_FAILED \
          "Could not determine Pacman update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$PACKAGE_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
    elif [[ "$OS" =~ Alpine ]]; then
      local package_count_command package_count_result
      if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND apk) ||
        ! package_count_result=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "$package_count_command") ||
        ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" apk "null" "null" error PACKAGE_COUNT_FAILED \
          "Could not determine APK update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$PACKAGE_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
    elif [[ "$OS" =~ CentOS ]]; then
      local rpm_count_command rpm_count_result
      if ! rpm_count_command=$(RPM_COUNT_REMOTE_COMMAND); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" yum "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! rpm_count_result=$(RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "$rpm_count_command"); then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" yum "null" "null" error RPM_COUNT_UNAVAILABLE \
          "Could not determine RPM update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! PARSE_RPM_UPDATE_COUNTS "$rpm_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" yum "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$RPM_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
    fi
    if [[ ${OS,,} =~ ubuntu|mint|kali|debian|devuan ]]; then
      SSH_MODEL_UPDATES=$((SECURITY_APT_UPDATES + NORMAL_APT_UPDATES))
      SSH_MODEL_STATUS=ok
      [[ "$SSH_MODEL_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]] && SSH_MODEL_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" apt "$SSH_MODEL_UPDATES" "${REBOOT_REQUIRED:-false}" "$SSH_MODEL_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES" "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ ${OS,,} =~ fedora ]]; then
      STATUS_MODEL_STATUS=ok
      [[ "${UPDATES:-0}" -gt 0 ]] && STATUS_MODEL_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" dnf "${UPDATES:-0}" false "$STATUS_MODEL_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ ${OS,,} =~ arch ]]; then
      STATUS_MODEL_STATUS=ok
      [[ "${UPDATES:-0}" -gt 0 ]] && STATUS_MODEL_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" pacman "${UPDATES:-0}" false "$STATUS_MODEL_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ ${OS,,} =~ alpine ]]; then
      STATUS_MODEL_STATUS=ok
      [[ "${UPDATES:-0}" -gt 0 ]] && STATUS_MODEL_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" apk "${UPDATES:-0}" false "$STATUS_MODEL_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ ${OS,,} =~ centos ]]; then
      STATUS_MODEL_STATUS=ok
      [[ "${UPDATES:-0}" -gt 0 ]] && STATUS_MODEL_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" yum "${UPDATES:-0}" false "$STATUS_MODEL_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    else
      STATUS_MODEL_RECORD "$VM" vm ssh true "$OS" "" "null" "null" unsupported UNSUPPORTED_OS "No supported updater detected"
    fi
  fi
}

CHECK_VM_QEMU () {
  local OS_INFO OS_NAME OS_NAME_LOWER OS_VERSION="" OS_INFO_ID="" os_info_rc=0
  # A successful agent ping proves QGA transport without assuming that the
  # guest contains a Linux executable such as /bin/true.  FreeBSD/pfSense
  # commonly has a working agent but no Linux guest-exec environment.
  CHECK_REMOTE_TARGET_PHASE qga_ping_start
  if timeout 10 qm agent "$VM" ping >/dev/null 2>&1; then
    CHECK_REMOTE_TARGET_PHASE qga_ping_end rc=0
  else
    local qga_ping_rc=$?
    CHECK_REMOTE_TARGET_PHASE qga_ping_end "rc=$qga_ping_rc reason=transport_failed"
    local qga_message="QEMU Guest Agent ping failed"
    [[ -n "${CHECK_SSH_FALLBACK_ERROR:-}" ]] && qga_message="${CHECK_SSH_FALLBACK_ERROR}; ${qga_message}"
    STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" error QGA_TRANSPORT "$qga_message"
    return 1
  fi
  CHECK_REMOTE_TARGET_PHASE qga_osinfo_start timeout=15
  if OS_INFO=$(timeout --kill-after=2s 15 qm guest cmd "$VM" get-osinfo 2>/dev/null); then
    os_info_rc=0
  else
    os_info_rc=$?
  fi
  CHECK_REMOTE_TARGET_PHASE qga_osinfo_end "rc=$os_info_rc"
  if [[ "$os_info_rc" -eq 124 || "$os_info_rc" -eq 137 ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" error QGA_OSINFO_TIMEOUT \
      "QEMU Guest Agent OS information request timed out for VM $VM"
    return 1
  fi
  # Keep the raw name fields for guest-specific handlers such as Windows,
  # but derive one canonical display name from the QGA JSON.
  OS=$(printf '%s\n' "$OS_INFO" | grep name || true)
  OS_NAME=$(printf '%s' "$OS_INFO" | python3 -c '
import json
import sys

try:
    data = json.load(sys.stdin)
except (ValueError, TypeError):
    raise SystemExit(1)

print(data.get("pretty-name") or data.get("name") or "")
' 2>/dev/null || true)

  # Compatibility fallback for non-JSON get-osinfo output.
  if [[ -z "$OS_NAME" ]]; then
    OS_NAME=$(printf '%s\n' "$OS_INFO" |
      sed -nE 's/^[[:space:]]*"pretty-name"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' |
      head -n 1)
  fi
  if [[ -z "$OS_NAME" ]]; then
    OS_NAME=$(printf '%s\n' "$OS_INFO" |
      sed -nE 's/^[[:space:]]*"name"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' |
      head -n 1)
  fi
  OS_NAME_LOWER="${OS_NAME,,}"
  OS_INFO_ID=$(printf '%s' "$OS_INFO" | python3 -c '
import json
import sys

try:
    data = json.load(sys.stdin)
except (ValueError, TypeError):
    raise SystemExit(1)

print(data.get("id") or "")
' 2>/dev/null || true)

  # Home Assistant OS exposes a stable "id": "haos" through QGA.
  # Its updates are managed by the HA CLI rather than a Linux package manager.
  if [[ "$OS_INFO_ID" == haos ]]; then
    CHECK_VM_QEMU_HAOS
    return $?
  fi

  # FreeBSD/pfSense commonly exposes its identity through kernel-version
  # rather than the optional QGA `name` field. Checks are read-only and do
  # not depend on the FreeBSD update setting.
  if [[ "${OS_INFO,,}" =~ freebsd|pfsense ]]; then
    if [[ "${OS_INFO,,}" =~ pfsense ]]; then
      OS_NAME=pfSense
    else
      OS_NAME=FreeBSD
    fi
    OS_VERSION=$(printf '%s\n' "$OS_INFO" | sed -nE 's/.*kernel-version[^:]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)
    [[ "$OS_VERSION" =~ [0-9] ]] && OS_NAME="${OS_NAME} / ${OS_VERSION}"
    OS_NAME_LOWER="${OS_NAME,,}"
  fi
  if [[ "${OS_INFO,,}" =~ windows ]]; then
    CHECK_VM_QEMU_WINDOWS
    return
  fi
  if [[ "$OS_NAME_LOWER" =~ freebsd|pfsense ]]; then
    local package_count_command package_count_result
    if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND pkg); then
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS_NAME" pkg "null" "null" error PACKAGE_COUNT_UNAVAILABLE \
        "pkg count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 1
    fi
    QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- sh -c "$package_count_command"
    if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
      STATUS_MODEL_RECORD "$VM" vm qga false "$OS_NAME" pkg "null" "null" \
        error QGA_TRANSPORT "QEMU Guest Agent transport failed during pkg check: ${QEMU_EXEC_OUTPUT}" \
        "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 1
    fi
    if [[ "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS_NAME" pkg "null" "null" \
        error QGA_GUEST_EXEC "pkg version failed for VM $VM: ${QEMU_EXEC_OUTPUT}" \
        "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 1
    fi
    package_count_result="$QEMU_EXEC_STDOUT"
    if ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS_NAME" pkg "null" "null" error PACKAGE_COUNT_INVALID \
        "pkg update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
      return 1
    fi
    UPDATES=$PACKAGE_COUNTS_TOTAL
    [[ "$UPDATES" -gt 0 ]] && echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
    [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
    QEMU_PKG_STATUS=ok
    [[ "$UPDATES" -gt 0 ]] && QEMU_PKG_STATUS=updates_available
    STATUS_MODEL_RECORD "$VM" vm qga true "$OS_NAME" pkg "$UPDATES" false "$QEMU_PKG_STATUS" "" "" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now
    return 0
  fi
  # Guest-specific handlers above may use the raw get-osinfo fields.
  # Generic Linux checks and status records use the canonical QGA name.
  OS="$OS_NAME"

  # Do not guess a Linux guest from a successful QGA ping alone.  In the
  # read-only onboarding mode an unknown OS must not trigger a Linux-specific
  # guest-exec probe and turn a reachable agent into a false transport error.
  if [[ "${INITIAL_INVENTORY:-false}" == true && -z "$OS_NAME_LOWER" ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga true "" "" "null" "null" \
      not_checked UNSUPPORTED_GUEST_OS \
      "QEMU Guest Agent is reachable, but the guest OS could not be identified" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 0
  fi
  # Use an explicit successful command for the QGA readiness probe.  The
  # shell builtin/executable `test` without arguments intentionally exits 1,
  # which must not be mistaken for a guest-agent transport failure.
  CHECK_REMOTE_TARGET_PHASE qga_readiness_exec_start timeout=30
  QEMU_GUEST_EXEC_READONLY "$VM" --timeout 30 -- /bin/true
  CHECK_REMOTE_TARGET_PHASE qga_readiness_exec_end "transport_rc=$QEMU_EXEC_TRANSPORT_RC guest_rc=${QEMU_EXEC_EXITCODE:-unknown} error=${QEMU_EXEC_ERROR_CLASS:-none}"
  if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga false "" "" "null" "null" error QGA_TRANSPORT "${QEMU_EXEC_OUTPUT}"
    return 1
  fi
  if [[ "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga true "" "" "null" "null" error GUEST_COMMAND_FAILED \
      "QEMU Guest Agent is reachable, but the guest command failed (exit code $QEMU_EXEC_EXITCODE): ${QEMU_EXEC_OUTPUT}"
    return 1
  fi
  if [[ $QEMU_EXEC_TRANSPORT_RC -eq 0 && "$QEMU_EXEC_EXITCODE" -eq 0 ]]; then
    if ! GUEST_INTERNET_PREFLIGHT_RETRY GUEST_INTERNET_PREFLIGHT_QGA "$VM"; then
      GUEST_CONNECTIVITY_FAILURE VM "$VM" "Internet connectivity check failed for VM $VM; package check skipped" qga
      return $?
    fi
    KERNEL=$(printf '%s\n' "$OS_INFO" | grep kernel-version || true)
#    if [[ "$KERNEL" =~ FreeBSD ]]; then
#      qm guest exec "$VM" -- tcsh -c "pkg update"
#      return
#    fi
    if [[ ${OS,,} =~ ubuntu|mint|kali|debian|devuan ]]; then
      local apt_count_command
      if ! apt_count_command=$(APT_COUNT_REMOTE_COMMAND); then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apt "null" "null" error APT_COUNT_UNAVAILABLE \
          "APT count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      CHECK_REMOTE_TARGET_PHASE apt_count_start timeout=120
      QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- bash -c "$apt_count_command"
      CHECK_REMOTE_TARGET_PHASE apt_count_end "transport_rc=$QEMU_EXEC_TRANSPORT_RC guest_rc=${QEMU_EXEC_EXITCODE:-unknown} error=${QEMU_EXEC_ERROR_CLASS:-none}"
      if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apt "null" "null" error APT_COUNT_UNAVAILABLE \
          "Could not determine APT update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if ! PARSE_APT_UPDATE_COUNTS "$QEMU_EXEC_STDOUT"; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apt "null" "null" error APT_COUNT_UNAVAILABLE \
          "APT update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      if [[ "$SECURITY_APT_UPDATES" -gt 0 ]]; then SECURITY_UPDATES_AVALABLE=true; fi
      CHECK_REMOTE_TARGET_PHASE reboot_marker_start timeout=120
      QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- bash -c '[ -f /var/run/reboot-required.pkgs ]'
      CHECK_REMOTE_TARGET_PHASE reboot_marker_end "transport_rc=$QEMU_EXEC_TRANSPORT_RC guest_rc=${QEMU_EXEC_EXITCODE:-unknown} error=${QEMU_EXEC_ERROR_CLASS:-none}"
      if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
        echo -e "${RD}QEMU reboot check failed for VM $VM: ${QEMU_EXEC_OUTPUT}${CL}"
        return 1
      fi
      EXITCODE=$QEMU_EXEC_EXITCODE
      EXITCODE=${EXITCODE:-1}
      if [[ "$EXITCODE" -eq 0 ]]; then
        REBOOT_REQUIRED=true
      fi
      if [[ "$SECURITY_APT_UPDATES" -gt 0 || "$NORMAL_APT_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      if [[ "$REBOOT_REQUIRED" == true ]]; then echo -e "${OR} Reboot required${CL}"; fi
      if [[ "$SECURITY_APT_UPDATES" -gt 0 || "$NORMAL_APT_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]]; then
        PRINT_UPDATE_SPLIT "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES"
      fi
      QEMU_APT_UPDATES=$((SECURITY_APT_UPDATES + NORMAL_APT_UPDATES))
      QEMU_APT_STATUS=ok
      [[ "$QEMU_APT_UPDATES" -gt 0 || "$REBOOT_REQUIRED" == true ]] && QEMU_APT_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apt "$QEMU_APT_UPDATES" "$REBOOT_REQUIRED" "$QEMU_APT_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES" "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ "$OS" =~ Fedora ]]; then
      local rpm_count_command rpm_count_result
      if ! rpm_count_command=$(RPM_COUNT_REMOTE_COMMAND); then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" dnf "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- bash -c "$rpm_count_command"
      if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" dnf "null" "null" error RPM_COUNT_UNAVAILABLE \
          "Could not determine RPM update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      rpm_count_result="$QEMU_EXEC_STDOUT"
      if ! PARSE_RPM_UPDATE_COUNTS "$rpm_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" dnf "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$RPM_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
      QEMU_DNF_STATUS=ok
      [[ "$UPDATES" -gt 0 ]] && QEMU_DNF_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS" dnf "$UPDATES" false "$QEMU_DNF_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ "$OS" =~ Arch ]]; then
      local package_count_command package_count_result
      if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND pacman); then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" pacman "null" "null" error PACKAGE_COUNT_UNAVAILABLE \
          "Pacman count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- sh -c "$package_count_command"
      if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" pacman "null" "null" error PACKAGE_COUNT_FAILED \
          "Could not determine Pacman update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      package_count_result="$QEMU_EXEC_STDOUT"
      if ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" pacman "null" "null" error PACKAGE_COUNT_INVALID \
          "Pacman update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$PACKAGE_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
      QEMU_PACMAN_STATUS=ok
      [[ "$UPDATES" -gt 0 ]] && QEMU_PACMAN_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS" pacman "$UPDATES" false "$QEMU_PACMAN_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ "$OS" =~ Alpine ]]; then
      local package_count_command package_count_result
      if ! package_count_command=$(PACKAGE_COUNT_REMOTE_COMMAND apk); then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apk "null" "null" error PACKAGE_COUNT_UNAVAILABLE \
          "APK count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- sh -c "$package_count_command"
      if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apk "null" "null" error PACKAGE_COUNT_FAILED \
          "Could not determine APK update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      package_count_result="$QEMU_EXEC_STDOUT"
      if ! PARSE_PACKAGE_UPDATE_COUNTS "$package_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apk "null" "null" error PACKAGE_COUNT_INVALID \
          "APK update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$PACKAGE_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
      QEMU_APK_STATUS=ok
      [[ "$UPDATES" -gt 0 ]] && QEMU_APK_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS" apk "$UPDATES" false "$QEMU_APK_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    elif [[ "$OS" =~ CentOS ]]; then
      local rpm_count_command rpm_count_result
      if ! rpm_count_command=$(RPM_COUNT_REMOTE_COMMAND); then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" yum "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM count helper is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- bash -c "$rpm_count_command"
      if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 || "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" yum "null" "null" error RPM_COUNT_UNAVAILABLE \
          "Could not determine RPM update counts for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      rpm_count_result="$QEMU_EXEC_STDOUT"
      if ! PARSE_RPM_UPDATE_COUNTS "$rpm_count_result"; then
        STATUS_MODEL_RECORD "$VM" vm qga true "$OS" yum "null" "null" error RPM_COUNT_UNAVAILABLE \
          "RPM update count metadata is unavailable for VM $VM" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
        return 1
      fi
      UPDATES=$RPM_COUNTS_TOTAL
      if [[ "$UPDATES" -gt 0 ]]; then
        echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
      fi
      [[ "$UPDATES" -gt 0 ]] && PRINT_UPDATE_TOTAL "$UPDATES"
      QEMU_YUM_STATUS=ok
      [[ "$UPDATES" -gt 0 ]] && QEMU_YUM_STATUS=updates_available
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS" yum "$UPDATES" false "$QEMU_YUM_STATUS" "" "" "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now "" "" "" "" "${PACKAGE_DETAILS_JSON:-}"
    else
      STATUS_MODEL_RECORD "$VM" vm qga true "$OS" "" "null" "null" unsupported UNSUPPORTED_OS "No supported updater detected"
    fi
  fi
}

HAOS_PARSE_UPDATE_INFO () {
  python3 -c '
import json
import sys

try:
    payload = json.load(sys.stdin)
except (ValueError, TypeError):
    raise SystemExit(1)

if payload.get("result") != "ok" or not isinstance(payload.get("data"), dict):
    raise SystemExit(1)

data = payload["data"]
version = data.get("version")
update_available = data.get("update_available")

if not isinstance(version, str) or not version:
    raise SystemExit(1)
if not isinstance(update_available, bool):
    raise SystemExit(1)

print("{}\t{}".format(
    version,
    "true" if update_available else "false"
))
'
}

CHECK_VM_QEMU_HAOS () {
  local os_payload core_payload os_parsed core_parsed
  local os_version os_update core_version core_update
  local updates=0 status=ok display_os

  QEMU_GUEST_EXEC_READONLY "$VM" --timeout 60 -- /usr/bin/ha os info --raw-json
  if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga false "Home Assistant OS" ha \
      "null" false error QGA_TRANSPORT \
      "HAOS OS check failed: ${QEMU_EXEC_OUTPUT}" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi
  if [[ "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga true "Home Assistant OS" ha \
      "null" false error HAOS_CHECK \
      "ha os info failed: ${QEMU_EXEC_OUTPUT}" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi

  os_payload="$QEMU_EXEC_STDOUT"
  if ! os_parsed=$(printf '%s' "$os_payload" | HAOS_PARSE_UPDATE_INFO); then
    STATUS_MODEL_RECORD "$VM" vm qga true "Home Assistant OS" ha \
      "null" false error HAOS_INVALID_RESPONSE \
      "Invalid ha os info response" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi

  IFS=$'\t' read -r os_version os_update <<< "$os_parsed"

  QEMU_GUEST_EXEC_READONLY "$VM" --timeout 60 -- /usr/bin/ha core info --raw-json
  if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga false "Home Assistant OS ${os_version}" ha \
      "null" false error QGA_TRANSPORT \
      "HA Core check failed: ${QEMU_EXEC_OUTPUT}" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi
  if [[ "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
    STATUS_MODEL_RECORD "$VM" vm qga true "Home Assistant OS ${os_version}" ha \
      "null" false error HAOS_CHECK \
      "ha core info failed: ${QEMU_EXEC_OUTPUT}" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi

  core_payload="$QEMU_EXEC_STDOUT"
  if ! core_parsed=$(printf '%s' "$core_payload" | HAOS_PARSE_UPDATE_INFO); then
    STATUS_MODEL_RECORD "$VM" vm qga true "Home Assistant OS ${os_version}" ha \
      "null" false error HAOS_INVALID_RESPONSE \
      "Invalid ha core info response" \
      "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME"
    return 1
  fi

  IFS=$'\t' read -r core_version core_update <<< "$core_parsed"

  [[ "$os_update" == true ]] && updates=$((updates + 1))
  [[ "$core_update" == true ]] && updates=$((updates + 1))
  [[ "$updates" -gt 0 ]] && status=updates_available

  display_os="Home Assistant OS ${os_version}"
  [[ -n "$core_version" ]] && display_os+=" / Core ${core_version}"

  STATUS_MODEL_RECORD "$VM" vm qga true "$display_os" ha \
    "$updates" false "$status" "" "" \
    "${STATUS_MODEL_NODE:-$HOSTNAME}" "$STATUS_MODEL_GUEST_NAME" null null "" now

  if [[ "$updates" -gt 0 ]]; then
    echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
    PRINT_UPDATE_TOTAL "$updates"
  fi

  return 0
}

CHECK_VM_QEMU_WINDOWS () {
  local result marker check_status updates reboot message windows_os reachable=true error_code=WINDOWS_UPDATE_CHECK
  local windows_transport="${WINDOWS_CHECK_TRANSPORT:-qga}"
  local history_b64 history_json="" history_only="${UU_WINDOWS_HISTORY_ONLY:-false}"

  WINDOWS_CHECK_EXEC_READONLY() {
    if [[ "$windows_transport" != ssh ]]; then
      QEMU_GUEST_EXEC_READONLY "$@"
      return
    fi
    local output rc=0
    shift
    while (($# > 0)) && [[ "$1" != -- ]]; do shift; done
    [[ "${1:-}" == -- ]] && shift
    output=$(UU_SSH_COMMAND_TIMEOUT=120 RUN_SSH_COMMAND \
      "$WINDOWS_CHECK_SSH_HOST" "$WINDOWS_CHECK_SSH_PORT" "$WINDOWS_CHECK_SSH_USER" "$@" 2>&1) || rc=$?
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

  if [[ -n "${WINDOWS_CHECK_OS_NAME:-}" ]]; then
    windows_os="$WINDOWS_CHECK_OS_NAME"
  else
    windows_os=$(printf '%s\n' "$OS" | sed -nE 's/^[[:space:]]*"pretty-name"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' | head -n 1)
    if [[ -z "$windows_os" ]]; then
      windows_os=$(printf '%s\n' "$OS" | sed -nE 's/^[[:space:]]*"name"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' | head -n 1)
    fi
  fi
  windows_os="${windows_os:-Windows}"
  if ! declare -f WINDOWS_POWERSHELL_ENCODE >/dev/null 2>&1; then
    STATUS_MODEL_RECORD "$VM" vm "$windows_transport" true "$windows_os" windows-update "null" "null" error WINDOWS_HELPER_MISSING "Windows update helper is not installed"
    return 1
  fi
  if [[ "$history_only" == true ]]; then
    WINDOWS_CHECK_EXEC_READONLY "$VM" --timeout 120 -- powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$(WINDOWS_POWERSHELL_ENCODE history 20)"
  else
    WINDOWS_CHECK_EXEC_READONLY "$VM" --timeout 120 -- powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$(WINDOWS_POWERSHELL_ENCODE check)"
  fi
  if [[ $QEMU_EXEC_TRANSPORT_RC -ne 0 ]]; then
    reachable=false
    [[ "$windows_transport" == ssh ]] && error_code=SSH_TRANSPORT || error_code=QGA_TRANSPORT
    local qga_message="${QEMU_EXEC_OUTPUT}"
    [[ -n "${CHECK_SSH_FALLBACK_ERROR:-}" ]] && qga_message="${CHECK_SSH_FALLBACK_ERROR}; QGA: ${qga_message}"
    STATUS_MODEL_RECORD "$VM" vm "$windows_transport" "$reachable" "$windows_os" windows-update "null" "null" error "$error_code" "$qga_message"
    return 1
  fi
  if [[ "$QEMU_EXEC_EXITCODE" -ne 0 ]]; then
    error_code=GUEST_COMMAND_FAILED
    STATUS_MODEL_RECORD "$VM" vm "$windows_transport" "$reachable" "$windows_os" windows-update "null" "null" error "$error_code" "${QEMU_EXEC_OUTPUT}"
    return 1
  fi
  if [[ "$history_only" == true ]]; then
    history_b64=$(printf '%s\n' "$QEMU_EXEC_STDOUT" | tr -d '\r' | sed -n 's/^UU_WINDOWS|history|//p' | tail -n 1)
    if [[ -z "$history_b64" ]]; then
      STATUS_MODEL_RECORD "$VM" vm "$windows_transport" true "$windows_os" windows-update "null" "null" error WINDOWS_HISTORY_UNAVAILABLE "Windows Update Agent history was not returned"
      return 1
    fi
    history_json=$(python3 - "$history_b64" <<'PY'
import base64
import json
import sys

try:
    raw = base64.b64decode(sys.argv[1], validate=True)
    if len(raw) > 262144:
        raise ValueError("history payload is too large")
    payload = json.loads(raw.decode("utf-8"))
    entries = payload.get("entries") if isinstance(payload, dict) else None
    if not isinstance(entries, list) or len(entries) > 50:
        raise ValueError("history payload is invalid")
    if payload.get("source") != "Windows Update Agent":
        raise ValueError("history source is invalid")
    normalized = {"source": payload["source"], "history": entries}
    if isinstance(payload.get("queried_at"), str):
        normalized["queried_at"] = payload["queried_at"]
    print(json.dumps(normalized, ensure_ascii=False, separators=(",", ":")))
except (ValueError, UnicodeError, json.JSONDecodeError, KeyError):
    raise SystemExit(1)
PY
    ) || history_json=""
    if [[ -z "$history_json" ]]; then
      STATUS_MODEL_RECORD "$VM" vm "$windows_transport" true "$windows_os" windows-update "null" "null" error WINDOWS_HISTORY_INVALID "Windows Update Agent history was invalid"
      return 1
    fi
    STATUS_MODEL_RECORD "$VM" vm "$windows_transport" true "$windows_os" windows-update "null" "null" history_only "" "" \
      "${STATUS_MODEL_NODE:-}" "${STATUS_MODEL_GUEST_NAME:-}" "null" "null" "$history_json"
    return 0
  fi
  result=$(printf '%s' "$QEMU_EXEC_STDOUT" | tr -d '\r' | sed -n '/^UU_WINDOWS|/p' | tail -n 1)
  IFS='|' read -r marker check_status updates reboot message <<< "$result"
  if [[ "$marker" != UU_WINDOWS || "$check_status" != ok || ! "$updates" =~ ^[0-9]+$ || ("$reboot" != true && "$reboot" != false) ]]; then
    STATUS_MODEL_RECORD "$VM" vm "$windows_transport" true "$windows_os" windows-update "null" "null" error WINDOWS_UPDATE_CHECK "Invalid Windows Update response: $result"
    return 1
  fi
  STATUS_MODEL_STATUS=ok
  [[ "$updates" -gt 0 || "$reboot" == true ]] && STATUS_MODEL_STATUS=updates_available
  history_b64=$(printf '%s\n' "$QEMU_EXEC_STDOUT" | tr -d '\r' | sed -n 's/^UU_WINDOWS|history|//p' | tail -n 1)
  if [[ -n "$history_b64" ]]; then
    history_json=$(python3 - "$history_b64" <<'PY'
import base64
import json
import sys

try:
    raw = base64.b64decode(sys.argv[1], validate=True)
    if len(raw) > 262144:
        raise ValueError("history payload is too large")
    payload = json.loads(raw.decode("utf-8"))
    entries = payload.get("entries") if isinstance(payload, dict) else None
    if not isinstance(entries, list) or len(entries) > 50:
        raise ValueError("history payload is invalid")
    if payload.get("source") != "Windows Update Agent":
        raise ValueError("history source is invalid")
    normalized = {"source": payload["source"], "history": entries}
    if isinstance(payload.get("queried_at"), str):
        normalized["queried_at"] = payload["queried_at"]
    print(json.dumps(normalized, ensure_ascii=False, separators=(",", ":")))
except (ValueError, UnicodeError, json.JSONDecodeError, KeyError):
    raise SystemExit(1)
PY
    ) || history_json=""
  fi
  STATUS_MODEL_RECORD "$VM" vm "$windows_transport" true "$windows_os" windows-update "$updates" "$reboot" "$STATUS_MODEL_STATUS" "" "" \
    "${STATUS_MODEL_NODE:-}" "${STATUS_MODEL_GUEST_NAME:-}" "null" "null" "$history_json" now
  if [[ "$updates" -gt 0 || "$reboot" == true ]]; then
    echo -e "${GN}VM ${BL}$VM${CL} : ${GN}$NAME${CL}"
    PRINT_UPDATE_SPLIT Unknown Unknown
  fi
  [[ "$reboot" == true ]] && echo -e "${OR} Reboot required${CL}"
  return 0
}

# Output to file
OUTPUT_TO_FILE () {
  if [[ "$RDU" != true && "$RICM" != true && "${UU_CHECK_OUTPUT_CAPTURE_ONLY:-false}" != true ]]; then
    touch "$CHECK_OUTPUT_FILE"
    exec > >(tee "$CHECK_OUTPUT_FILE")
    touch "$MAIL_OUTPUT_FILE"
  fi
}

# Exit
# shellcheck disable=SC2329
EXIT () {
  declare -F PROXMOX_TASK_CLEANUP_TEMP_FILES >/dev/null 2>&1 && PROXMOX_TASK_CLEANUP_TEMP_FILES
  if [[ "$RDU" != true && "$RICM" != true ]]; then
    # Close and drain the run-local tee before publishing or removing its
    # private output directory, including notification-deferred workers.
    exec 1>/dev/null
    wait
  fi
  # Create the mail output from the completed check output.
  if [[ "$RDU" != true && "$RICM" != true && "${UU_DEFER_NOTIFICATION:-false}" != true ]]; then
    if [[ -f "$CHECK_OUTPUT_FILE" ]]; then
      local status_notification_sent=false
      # Apply the scheduled-check policy before any legacy renderer can run.
      # This keeps older fallback installations from bypassing the central
      # status-model gate when scheduled notifications are disabled.
      if [[ "${UU_JOB_SOURCE:-}" == scheduler || "${UU_SCHEDULED_CHECK:-false}" == true ]]; then
        local scheduled_email_enabled
        scheduled_email_enabled=$(awk -F'"' '/^EMAIL_DAILY_CHECK=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
        [[ "${scheduled_email_enabled:-true}" == true ]] || status_notification_sent=true
      fi
      if declare -f STATUS_MODEL_SEND_NOTIFICATION >/dev/null 2>&1 &&
        STATUS_MODEL_SEND_NOTIFICATION "$LOCAL_FILES/status.json" "$CONFIG_FILE"; then
        status_notification_sent=true
      fi
      # A scoped job owns its notification decision.  Never fall back to the
      # legacy global renderer, which would mix unrelated status records into
      # a single-target mail.
      if [[ "${UU_SINGLE_TARGET:-false}" == true ]]; then
        status_notification_sent=true
      fi
      if [[ "$status_notification_sent" != true ]]; then
        {
          echo -e "Available Updates:"
          echo -e "S = Security / N = Normal\n"
          if declare -f STATUS_MODEL_STRIP_ANSI >/dev/null 2>&1; then
            STATUS_MODEL_STRIP_ANSI < "$CHECK_OUTPUT_FILE"
          else
            sed -r \
              -e "s/\x1B\[[0-?]*[ -/]*[@-~]//g" \
              -e "s/\x1B\][^\x07]*(\x07|\x1B\\\\)//g" \
              -e "s/\[[0-9]{1,3}(;[0-9]{1,3})*m//g" |
              "$CHECK_OUTPUT_FILE"
          fi
        } > "$MAIL_OUTPUT_FILE"
        chmod 640 "$MAIL_OUTPUT_FILE"
        if [[ $(stat -c%s "$MAIL_OUTPUT_FILE") -gt 46 ]]; then
          if declare -f STATUS_MODEL_SEND_MULTIPART_MAIL >/dev/null 2>&1; then
            STATUS_MODEL_SEND_MULTIPART_MAIL \
              "Ultimate Updater summary - $HOSTNAME" \
              "$EMAIL_SENDER" \
              "$EMAIL_USER" < "$MAIL_OUTPUT_FILE"
          elif declare -f STATUS_MODEL_SEND_HTML_MAIL >/dev/null 2>&1; then
            STATUS_MODEL_SEND_HTML_MAIL \
              "Ultimate Updater summary - $HOSTNAME" \
              "$EMAIL_SENDER" \
              "$EMAIL_USER" < "$MAIL_OUTPUT_FILE"
          elif declare -f STATUS_MODEL_SEND_TEXT_MAIL >/dev/null 2>&1; then
            STATUS_MODEL_SEND_TEXT_MAIL \
              "Ultimate Updater summary - $HOSTNAME" \
              "$EMAIL_SENDER" \
              "$EMAIL_USER" < "$MAIL_OUTPUT_FILE"
          else
            mail \
              -a 'Content-Type: text/plain; charset=UTF-8' \
              -a 'Content-Transfer-Encoding: 8bit' \
              -r "$EMAIL_SENDER" \
              -s "Ultimate Updater summary - $HOSTNAME" \
              "$EMAIL_USER" < "$MAIL_OUTPUT_FILE"
          fi
        elif [[ "$EMAIL_NO_UPDATES" == true ]]; then
          if declare -f STATUS_MODEL_SEND_MULTIPART_MAIL >/dev/null 2>&1; then
            printf '%s\n' "No updates found during search" |
              STATUS_MODEL_SEND_MULTIPART_MAIL \
                "Ultimate Updater" "$EMAIL_SENDER" "$EMAIL_USER"
          elif declare -f STATUS_MODEL_SEND_HTML_MAIL >/dev/null 2>&1; then
            printf '%s\n' "No updates found during search" |
              STATUS_MODEL_SEND_HTML_MAIL \
                "Ultimate Updater" "$EMAIL_SENDER" "$EMAIL_USER"
          elif declare -f STATUS_MODEL_SEND_TEXT_MAIL >/dev/null 2>&1; then
            printf '%s\n' "No updates found during search" |
              STATUS_MODEL_SEND_TEXT_MAIL \
                "Ultimate Updater" "$EMAIL_SENDER" "$EMAIL_USER"
          else
            printf '%s\n' "No updates found during search" |
              mail \
                -a 'Content-Type: text/plain; charset=UTF-8' \
                -a 'Content-Transfer-Encoding: 8bit' \
                -r "$EMAIL_SENDER" \
                -s "Ultimate Updater" \
                "$EMAIL_USER"
          fi
        fi
      fi
    fi
  fi
  if [[ "${UU_REMOTE_DEFER_STATUS_FINISH:-false}" != true ]] &&
    declare -f STATUS_MODEL_CLEANUP >/dev/null 2>&1; then
    STATUS_MODEL_CLEANUP
  fi
  if [[ "$CHECK_RUNTIME_OWNED" == true && -n "$JOB_RUNTIME_WORK_DIR" &&
    "$JOB_RUNTIME_WORK_DIR" == "$LOCAL_FILES"/temp/check.* && ! -L "$JOB_RUNTIME_WORK_DIR" ]]; then
    PUBLISH_CHECK_OUTPUT || true
    rm -rf -- "$JOB_RUNTIME_WORK_DIR" || true
  fi
}
trap EXIT EXIT

# Run

# Debug
DEBUG=$(awk -F'"' '/^DEBUG=/ {print $2}' $CONFIG_FILE)
if [[ "$DEBUG" == true ]]; then
  set -x
fi

# Check Cluster Mode
if [[ -f /etc/corosync/corosync.conf ]]; then
  HOSTS=$(awk '/ring0_addr/{print $2}' "/etc/corosync/corosync.conf")
  MODE="Cluster"
else
  MODE="Host"
fi

# Read config
READ_WRITE_CONFIG
if ! INITIALIZE_CHECK_RUNTIME_PATHS; then
  printf 'Could not initialize an isolated check runtime directory.\n' >&2
  exit 1
fi
CHECK_HARD_FAILURE_FILE="$TEMP_STATE_DIR/check.hard-failure"
CHECK_ZERO_TARGET_FILE="$TEMP_STATE_DIR/check.zero-target"
CHECK_RUN_META_FILE="$TEMP_STATE_DIR/check.run-meta"
rm -f -- "$CHECK_HARD_FAILURE_FILE" "$CHECK_ZERO_TARGET_FILE" "$CHECK_RUN_META_FILE"
STATUS_MODEL_ENABLED=false
status_model_init_rc=0
if [[ ! -f "$STATUS_MODEL_SCRIPT" ]]; then
  CHECK_FAILURE=1
  mark_check_hard_failure
fi
CHECK_REMOTE_TARGET_PHASE status_model_init_start
if STATUS_MODEL_INIT; then
  STATUS_MODEL_ENABLED=true
else
  status_model_init_rc=$?
  CHECK_FAILURE=1
  mark_check_hard_failure
fi
CHECK_REMOTE_TARGET_PHASE status_model_init_end "rc=$status_model_init_rc enabled=$STATUS_MODEL_ENABLED"
STATUS_MODEL_DIAGNOSTIC "STATUS_MODEL_INIT node=${STATUS_MODEL_NODE:-${HOSTNAME:-unknown}} script=${STATUS_MODEL_SCRIPT:-unknown} file=${STATUS_MODEL_FILE:-unknown} records=${STATUS_MODEL_RECORD_FILE:-unknown} enabled=$STATUS_MODEL_ENABLED rc=$status_model_init_rc"
if [[ "${UU_REMOTE_WORKER_PROVENANCE:-false}" == true ]] &&
  declare -F UU_WORKER_PROVENANCE_DIAGNOSTIC >/dev/null 2>&1; then
  UU_WORKER_PROVENANCE_DIAGNOSTIC \
    "${UU_REMOTE_PROVENANCE_TARGET:-${2:-host:${STATUS_MODEL_NODE:-unknown}}}" \
    "${UU_REMOTE_PROVENANCE_KIND:-host}" \
    "${UU_REMOTE_PROVENANCE_OWNER_NODE:-${STATUS_MODEL_NODE:-unknown}}" ||
    STATUS_MODEL_DIAGNOSTIC "REMOTE_WORKER_PROVENANCE target=unknown kind=unknown owner_node=unknown controller_commit=unknown remote_installed_commit=unknown worker_commit=unknown reason=invalid_context"
fi
# Owner reconciliation is enforced per Proxmox guest immediately before its
# check preflight.  A blocked guest must not prevent unrelated guests, hosts,
# or external targets in the same check run from being processed.
if [[ -n "${UU_JOB_SOURCE:-}" ]]; then
  STATUS_MODEL_DIAGNOSTIC "REMOTE_JOB_SOURCE=${UU_JOB_SOURCE} REMOTE_INITIAL_INVENTORY=$INITIAL_INVENTORY"
fi
if CHECK_GLOBAL_INTERNET_REQUIRED "${1:-}"; then
  if ! CHECK_GLOBAL_INTERNET; then
    host_connectivity_node="${STATUS_MODEL_NODE:-$(hostname -s 2>/dev/null || hostname)}"
    host_connectivity_code="${CHECK_GLOBAL_INTERNET_ERROR_CODE:-CONNECTIVITY_CHECK_UNCLASSIFIED}"
    host_connectivity_message="${CHECK_GLOBAL_INTERNET_ERROR_MESSAGE:-The host connectivity probe result could not be classified.}"
    host_connectivity_rc="${CHECK_GLOBAL_INTERNET_ERROR_RC:-unknown}"
    STATUS_MODEL_RECORD "host:$host_connectivity_node" host local true "${HOST_OS:-unknown}" "" "null" "null" \
      error "$host_connectivity_code" "$host_connectivity_message" \
      "$host_connectivity_node" "$host_connectivity_node"
    STATUS_MODEL_DIAGNOSTIC "HOST_CONNECTIVITY_CHECK_FAILURE node=$host_connectivity_node code=$host_connectivity_code rc=$host_connectivity_rc"
    printf '⚠ Host check failed [%s, exit %s]: %s\n' \
      "$host_connectivity_code" "$host_connectivity_rc" "$host_connectivity_message" >&2
    mark_check_hard_failure
    exit 2
  fi
  STATUS_MODEL_DIAGNOSTIC "HOST_INTERNET_PREFLIGHT=pass"
fi
ARGUMENTS "$@"
# Print any tag selection summary captured during config parse
if [[ "$RDU" != true && "$RICM" != true && "$TAG_OUTPUT" != false && "${UU_SINGLE_TARGET_CHECK:-false}" != true ]]; then if declare -f print_tag_log >/dev/null 2>&1; then print_tag_log; fi; fi

RUN_AUTOMATIC_CHECK_DISPATCH () {
  if [[ "$MODE" =~ Cluster ]]; then HOST_CHECK_START; else
    if [[ "$WITH_HOST" == true ]] && { [[ "${UU_CHECK_SCOPE:-}" == host || "$USE_INTERNAL_TARGET_SELECTION" != true ]] || TARGET_SELECTION_ALLOWS check "host:$(hostname -s 2>/dev/null || hostname)" "host:$(hostname -s 2>/dev/null || hostname)"; }; then CHECK_HOST_ITSELF; fi
    if [[ "$WITH_LXC" == true ]]; then CONTAINER_CHECK_START; fi
    if [[ "$WITH_VM" == true ]]; then VM_CHECK_START; fi
  fi
}

# Run without commands (Automatic Mode)
if [[ "$COMMAND" != true && "$RDU" == true ]]; then
  OUTPUT_TO_FILE
elif [[ "$COMMAND" != true ]]; then
  OUTPUT_TO_FILE
  RUN_AUTOMATIC_CHECK_DISPATCH
fi

# Refresh the local MOTD version cache without making the login path depend on GitHub.
UPDATE_VERSION_CACHE >/dev/null 2>&1 || true
if [[ "$STATUS_MODEL_ENABLED" == true && "${UU_REMOTE_DEFER_STATUS_FINISH:-false}" != true ]]; then
  if STATUS_MODEL_GLOBAL_SCOPE_IS_PARTIAL; then
    STATUS_MODEL_PARTIAL=true
  fi
  if [[ "${UU_GLOBAL_CHECK:-false}" == true && ! -s "${STATUS_MODEL_RECORD_FILE:-}" ]]; then
    STATUS_MODEL_PARTIAL=true
    STATUS_MODEL_MARK_ZERO_TARGETS
  fi
  STATUS_MODEL_WRITE_RUN_META
  if declare -f STATUS_MODEL_HAS_FAILURES >/dev/null 2>&1 && STATUS_MODEL_HAS_FAILURES; then
    CHECK_FAILURE=1
  fi
  status_finish_rc=0
  status_finish_error_file="${STATUS_MODEL_DIAGNOSTICS_FILE:-$LOCAL_FILES/.status-model-diagnostics.$$}.finish-error"
  STATUS_MODEL_FINISH >/dev/null 2>"$status_finish_error_file" || status_finish_rc=$?
  if [[ "$status_finish_rc" -ne 0 ]]; then
    CHECK_FAILURE=1
    mark_check_hard_failure
    # The run summary is captured before the status merge. If the merge
    # rejects package provenance, do not report those uncommitted counts as
    # the result of a successful check.
    rm -f -- "$CHECK_RUN_META_FILE"
  fi
  status_finish_reason=none
  if [[ -s "$status_finish_error_file" ]]; then
    status_finish_reason=$(tr '\n' ' ' < "$status_finish_error_file" | cut -c1-500)
  fi
  status_finish_exists=false
  [[ -s "${STATUS_MODEL_FILE:-}" ]] && status_finish_exists=true
  status_finish_size=0
  if [[ "$status_finish_exists" == true ]]; then
    status_finish_size=$(stat -c '%s' "$STATUS_MODEL_FILE" 2>/dev/null || printf '0')
  fi
  STATUS_MODEL_DIAGNOSTIC "STATUS_MODEL_FINISH node=${STATUS_MODEL_NODE:-${HOSTNAME:-unknown}} file=${STATUS_MODEL_FILE:-unknown} records=${STATUS_MODEL_RECORD_FILE:-unknown} rc=$status_finish_rc exists=$status_finish_exists size=$status_finish_size reason=$status_finish_reason"
  rm -f -- "$status_finish_error_file"
fi

exit "$CHECK_FAILURE"
