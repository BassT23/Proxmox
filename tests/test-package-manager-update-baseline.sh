#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034 # Production functions are sourced from an extracted fixture and consume these mocks.
# Exercise production guest-update functions with mocked transport and package
# commands. No package manager, Proxmox command, SSH connection, or guest runs.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
FUNCTIONS="$WORK_DIR/production-functions.sh"
: > "$FUNCTIONS"

extract_function() {
  local name=$1
  awk -v name="$name" '$0 ~ ("^" name "[[:space:]]*\\(\\)[[:space:]]*\\{") {copy=1} copy {print} copy && /^}/ {exit}' \
    "$ROOT_DIR/update.sh" >> "$FUNCTIONS"
}

for function_name in \
  CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE \
  GUEST_UPDATE_PENDING_BASELINE_FAILURE \
  REQUIRE_EXISTING_GUEST_UPDATE_BASELINE \
  VM_REFRESH_PENDING_BEFORE \
  CAPTURE_GUEST_UPDATE_BASELINE \
  REFRESH_GUEST_PACKAGE_BASELINE \
  APT_FRONTEND_PREFIX \
  APT_CLEANING_FAILED RUN_APT_CLEANING_STEP FINALIZE_GUEST_POST_UPDATE_STATUS \
  RUN_APT_MUTATION GUEST_APT_MUTATION_COMPLETION_UNVERIFIED \
  QUEUE_GUEST_POST_UPDATE_CHECK \
  GUEST_LIFECYCLE_TARGET_OPERATION_ID \
  GUEST_LIFECYCLE_BEGIN GUEST_LIFECYCLE_PROBE_OBSERVATION \
  GUEST_LIFECYCLE_PROBE_CLASSIFICATION GUEST_LIFECYCLE_PROBE_TRANSPORT \
  GUEST_LIFECYCLE_PROBE_MARKER GUEST_LIFECYCLE_SET_FAILURE_CLASS \
  GUEST_LIFECYCLE_ASSERT_OPERATIONAL \
  GUEST_LIFECYCLE_ABORT_UPDATE GUEST_LIFECYCLE_MUTATION_GUARD \
  GUEST_LIFECYCLE_MAY_RESTORE_STOPPED \
  CONTAINER_UPDATE_START \
  RUN_QEMU_DURABLE \
  VM_APT_UPGRADE_VERB \
  UPDATE_CONTAINER UPDATE_VM UPDATE_VM_QEMU; do
  extract_function "$function_name"
done
extract_function UPDATE_GUEST_TEMPLATE_PREFLIGHT
awk '/^PROXMOX_GUEST_WAIT_READY\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
  "$ROOT_DIR/target-runtime.sh" >> "$FUNCTIONS"

cat > "$WORK_DIR/check.sh" <<'CHECK'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${UU_JOB_SOURCE:-}" != update-baseline ]]; then
  echo 'unexpected check invocation' >&2
  exit 64
fi
kind=$1 target=$2
if [[ "${BASELINE_CHECK_RC:-0}" -ne 0 ]]; then
  if [[ -n "${BASELINE_DIAGNOSTIC_CODE:-}" ]]; then
    target_type=lxc
    [[ "$kind" == cvm ]] && target_type=vm
    printf 'PACKAGE_CHECK_FAILURE target=%s:%s code=%s rc=%s\n' \
      "$target_type" "$target" "$BASELINE_DIAGNOSTIC_CODE" "$BASELINE_DIAGNOSTIC_RC" >> "$STATUS_MODEL_DIAGNOSTICS_FILE"
  fi
  [[ -z "${BASELINE_CHECK_ERROR:-}" ]] || printf '%s\n' "$BASELINE_CHECK_ERROR" >&2
  exit "$BASELINE_CHECK_RC"
fi
target_type=lxc
[[ "$kind" == cvm ]] && target_type=vm
checked_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
check_status=ok
[[ "${FRESH_PACKAGE_COUNT:-0}" -gt 0 ]] && check_status=updates_available
printf 'baseline target=%s type=%s node=%s count=%s apk_index_refreshed=%s\n' \
  "$target" "$target_type" "$STATUS_MODEL_NODE" "$FRESH_PACKAGE_COUNT" \
  "${UU_APK_INDEX_ALREADY_REFRESHED:-false}" >> "$EVENTS"
if [[ "$target_type" == lxc && "${GUEST_OS:-}" == alpine &&
  "${UU_APK_INDEX_ALREADY_REFRESHED:-false}" != true ]]; then
  printf '%s\n' 'check index refresh' >> "$EVENTS"
fi
cat > "$STATUS_MODEL_FILE" <<JSON
{"schema_version":1,"generated_at":"$checked_at","targets":[{"id":"$target","type":"$target_type","node":"$STATUS_MODEL_NODE","reachable":true,"check_status":"$check_status","updates":{"available":$FRESH_PACKAGE_COUNT},"last_check":"$checked_at","package_checked_at":"$checked_at","package_data_invalidated":false,"package_mutation_in_progress":false}]}
JSON
CHECK
chmod 750 "$WORK_DIR/check.sh"

LOCAL_FILES="$WORK_DIR/bootstrap"
mkdir -p "$LOCAL_FILES"
source "$ROOT_DIR/status-model.sh"
source "$FUNCTIONS"

run_case() {
  local kind=$1 transport=$2 manager=$3 target_node=$4 fresh_count=${5:-2} failure=${6:-none} stopped=${7:-false} exit_on_error=${8:-true}
  local case_name="${kind}-${transport}-${manager}-${target_node}-${fresh_count}-${failure}-${stopped}"
  local case_dir="$WORK_DIR/$case_name" expected_refresh='' baseline_line install_line refresh_line
  mkdir -p "$case_dir/local/VMs" "$case_dir/temp"
  LOCAL_FILES="$case_dir/local" TEMP_STATE_DIR="$case_dir/temp"
  PROXMOX_GUEST_TEMPLATE_CLASSIFY() {
    PROXMOX_GUEST_TEMPLATE_STATE=normal PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=''
    return 0
  }
  PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL() {
    PROXMOX_GUEST_TEMPLATE_STATE=normal PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=''
    return 0
  }
  RECORD_INTENTIONAL_SKIP() { return 0; }
  CHECK_SCRIPT="$WORK_DIR/check.sh" STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh"
  STATUS_MODEL_FILE="$case_dir/local/status.json" STATUS_MODEL_NODE="$target_node"
  STATUS_MODEL_RECORD_FILE="$case_dir/local/records" STATUS_MODEL_GENERATION_FILE="$case_dir/local/generations"
  STATUS_MODEL_DIAGNOSTICS_FILE="$case_dir/local/diagnostics"
  CONFIG_FILE="$case_dir/update.conf" EVENTS="$case_dir/events"
  TARGET_RUNTIME_FILE="$ROOT_DIR/target-runtime.sh" CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh"
  INTERNAL_SSH_FILE="$ROOT_DIR/internal-ssh.sh" QGA_EXEC_SCRIPT="$ROOT_DIR/qga-guest-exec.sh"
  WINDOWS_UPDATE_FILE="$ROOT_DIR/windows-update.sh" TAG_FILTER_FILE="$ROOT_DIR/tag-filter.sh"
  APT_COUNT_SCRIPT="$ROOT_DIR/apt-count.py" APT_COUNT_SHELL_SCRIPT="$ROOT_DIR/apt-count.sh"
  RPM_COUNT_SCRIPT="$ROOT_DIR/rpm-count.py" PACKAGE_COUNT_SCRIPT="$ROOT_DIR/package-count.sh"
  CHECK_OUTPUT_FILE="$case_dir/local/check-output" MAIL_OUTPUT_FILE="$case_dir/local/mail-output"
  CHECK_LOG="$case_dir/check.log" FRESH_PACKAGE_COUNT="$fresh_count"
  FIXTURE_VM_TRANSPORT="$transport"
  BASELINE_CHECK_RC=0 FAIL_MODE="$failure" GUEST_OS=''
  BASELINE_DIAGNOSTIC_CODE='' BASELINE_DIAGNOSTIC_RC=''
  BASELINE_CHECK_ERROR='' DEBUG=false
  if [[ "$failure" == baseline ]]; then
    BASELINE_CHECK_RC=7
    BASELINE_DIAGNOSTIC_CODE=APT_INDEX_REFRESH_FAILED
    BASELINE_DIAGNOSTIC_RC=100
    BASELINE_CHECK_ERROR='E: Failed to fetch https://user:token@example.invalid/repo stable InRelease'
    DEBUG=true
  fi
  UU_JOB_SOURCE='' UU_PACKAGE_MUTATION_OPERATION_ID=''
  CLUSTER_TARGET_NODE="$target_node" SSH_VM_PORT=22 USER=root IP=fixture.invalid
  CONTAINER=1200 VM=1200 NAME=fixture OS='' KERNEL='' SSH_UNAME='' SSH_UNAME_VERSION=''
  CCONTAINER='' CVM='' CHECK_DIST=false SCRIPT_ONLY=false SCRIPT_ONLY_MODE=false
  SNAPSHOT=false BACKUP=false BACKUP_LXC_MP=false FREEBSD_UPDATES=true
  RUNNING_CONTAINER=true STOPPED_CONTAINER=true RUNNING_VM=true STOPPED_VM=true
  INCLUDE_PHASED_UPDATES=false DPKG_OPTIONS_STRING='' APT_FRONTEND_PREFIX=''
  UPDATE_FAILURE=false UPDATE_WARNING=false UPDATE_RESULT_RECORDED=false UPDATE_WARNING_REAL=false
  UPDATE_ABORT_AFTER_CURRENT_TARGET=false SAFETY_FAILURE=false EXIT_ON_ERROR="$exit_on_error"
  UPDATE_RESULT_TARGET='' UPDATE_POST_CHECK_PENDING_TARGET='' ERROR_CODE='' ERROR_MSG='' RESULT_MESSAGE=''
  SAFETY_FAILURE=false WILL_STOP=false START_WAITING=false START_WAITING=false
  UPDATE_STEP_OUTPUT='' QEMU_EXEC_OUTPUT='' CHECK_URL_EXE=ping CHECK_URL=example.invalid
  POST_UPDATE_STATUS_CAPTURE_RC=0 UU_POST_UPDATE_STATUS_CAPTURE=true
  UPDATE_ACTIVE_APT_MUTATION_KEY=""
  declare -gA UPDATE_TARGET_APT_CLEANING_FAILURE_STEP=() UPDATE_TARGET_APT_CLEANING_FAILURE_RC=()
  declare -gA UPDATE_TARGET_APT_CLEANING_FAILURE_MESSAGE=() UPDATE_TARGET_APT_MUTATION_UNVERIFIED=()
  APT_DPKG_LOCK_TIMEOUT=60 APT_INDEX_REFRESH_TIMEOUT=120
  PACMAN_ENVIRONMENT='' UPDATE_USER='' SSH_CONNECTION=''
  WELCOME_SCREEN=true
  SINGLE_UPDATE=true ONLY=1200 EXCLUDED='' SINGLE_TARGET_EXECUTED=false
  EFFECTIVE_HEADLESS() { return 0; }
  SCRIPT_ONLY_ENABLED() { return 1; }
  UPDATE_TARGET_CAPABILITY_GUARD() { return 0; }
  API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH() { return 0; }
  REQUIRE_PACKAGE_DATA_INVALIDATION() { return 0; }
  MARK_PACKAGE_DATA_INVALIDATED() {
    local node=${CLUSTER_TARGET_NODE:-$STATUS_MODEL_NODE} op="op-$case_name"
    PACKAGE_MUTATION_OPERATIONS["$1|$2|$node"]="$op"
    UU_PACKAGE_MUTATION_OPERATION_ID="$op"
    return 0
  }
  MARK_PACKAGE_DATA_MUTATION_COMPLETE() { return 0; }
  RUN_PROXMOX_COMMAND() {
    printf 'prox %s\n' "$*" >> "$EVENTS"
    [[ "$1" == pct && "$2" == start ]] && LXC_STATE='status: running'
    return 0
  }
  WAIT_FOR_BOOTUP_LXC() { return 0; }
  RESTORE_STOPPED_LXC() { LXC_STATE='status: stopped'; return 0; }
  CAPTURE_POST_UPDATE_STATUS() {
    printf 'post-check %s %s\n' "$1" "$2" >> "$EVENTS"
    POST_UPDATE_STATUS_CAPTURE_RC="${POST_CHECK_RC:-0}"
    return 0
  }
  UPDATE_GUEST_INTERNET_RETRY() { return 0; }
  GUEST_LIFECYCLE_PROBE() {
    local probe_transport=pct
    [[ "${1:-}" != vm ]] || probe_transport="${FIXTURE_VM_TRANSPORT:-qga}"
    printf 'UU_GUEST_PROBE_CLASS|ready\nUU_GUEST_TRANSPORT|%s\nUU_GUEST_READY|linux-non-systemd|fixture-boot\n' "$probe_transport"
  }
  CONTAINER_BACKUP() { return 0; }
  VM_BACKUP() { return 0; }
  DPKG_REPAIR_PREPARE() { return 0; }
  EXTRAS() { return 0; }
  RUN_GUEST_EXTRA_UPDATES() { EXTRAS; }
  TRIM_FILESYSTEM() { return 0; }
  AUTO_REBOOT_GUEST() { return 0; }
  RECORD_UPDATE_RESULT() { RESULT_STATUS=$2; RESULT_RC=${3:-0}; RESULT_CODE=${4:-}; RESULT_TARGET=$1; return 0; }
  ERROR() { UPDATE_FAILURE=true; RESULT_STATUS=failed; RESULT_RC="${ERROR_CODE:-1}"; RESULT_MESSAGE="$ERROR_MSG"; return 0; }
  RUN_SSH_COMMAND() { return 0; }
  INTERNAL_SSH_TARGET_STATE() { [[ "$transport" == ssh ]]; }
  INTERNAL_SSH_RESOLVE_VM() {
    INTERNAL_SSH_ENABLED=true INTERNAL_SSH_HOST=fixture.invalid INTERNAL_SSH_USER=root INTERNAL_SSH_PORT=22
    return 0
  }
  INTERNAL_SSH_USE_IDENTITY() { :; }
  WAIT_FOR_QGA() { QGA_ERROR=''; return 0; }
  QGA_CONFIG_ENABLED() { return 0; }
  CHECK_QGA_EXEC() { return 0; }
  VM_IS_WINDOWS() { return 1; }
  QUEUE_GUEST_POST_UPDATE_CHECK() { UPDATE_POST_CHECK_PENDING_TARGET=$1; }
  RUN_UPDATE_COMMAND() {
    local command="$*"
    printf 'command %s\n' "$command" >> "$EVENTS"
    UPDATE_STEP_OUTPUT=''
    if [[ "$FAIL_MODE" == refresh && "$command" =~ (apk[[:space:]]update|makecache|pkg[[:space:]]update) ]]; then
      UPDATE_STEP_OUTPUT='mock index refresh failure'
      return 41
    fi
    if [[ "$FAIL_MODE" == autoremove || "$FAIL_MODE" == autoremove-check ]] && [[ "$command" == *autoremove* ]]; then
      UPDATE_STEP_OUTPUT='mock autoremove failed after the package upgrade'
      return 53
    fi
    if [[ "$FAIL_MODE" == autoclean || "$FAIL_MODE" == autoclean-check ]] && [[ "$command" == *autoclean* ]]; then
      UPDATE_STEP_OUTPUT='mock autoclean failed after the package upgrade'
      return 54
    fi
    if [[ "$FAIL_MODE" == install && "$command" =~ (apt-get.*[[:space:]]upgrade|apk[[:space:]]upgrade|dnf[[:space:]].*upgrade|yum[[:space:]].*update|pacman[[:space:]]-Su|pkg[[:space:]]upgrade) ]]; then
      UPDATE_STEP_OUTPUT='mock package installation failure'
      return 42
    fi
    if [[ "$FAIL_MODE" == mutation-timeout && "$command" =~ apt-get.*upgrade ]]; then
      UPDATE_STEP_OUTPUT='mock APT command timed out while completion remained unknown'
      return 124
    fi
    if [[ "$FAIL_MODE" == mutation-ssh-loss && "$command" =~ apt-get.*upgrade ]]; then
      UPDATE_STEP_OUTPUT='mock SSH transport was lost during APT mutation'
      return 255
    fi
    if [[ "$FAIL_MODE" == mutation-interrupted && "$command" =~ apt-get.*upgrade ]]; then
      UPDATE_STEP_OUTPUT='mock APT mutation was interrupted before completion was confirmed'
      return 143
    fi
    return 0
  }
  RUN_QEMU_COMMAND() {
    local command="$*"
    printf 'qga %s\n' "$command" >> "$EVENTS"
    QEMU_EXEC_OUTPUT=''
    if [[ "$FAIL_MODE" == refresh && "$command" =~ (apk[[:space:]]update|makecache|pkg[[:space:]]update) ]]; then
      QEMU_EXEC_OUTPUT='mock index refresh failure'
      return 41
    fi
    if [[ "$FAIL_MODE" == autoremove || "$FAIL_MODE" == autoremove-check ]] && [[ "$command" == *autoremove* ]]; then
      QEMU_EXEC_OUTPUT='mock autoremove failed after the package upgrade'
      return 53
    fi
    if [[ "$FAIL_MODE" == autoclean || "$FAIL_MODE" == autoclean-check ]] && [[ "$command" == *autoclean* ]]; then
      QEMU_EXEC_OUTPUT='mock autoclean failed after the package upgrade'
      return 54
    fi
    if [[ "$FAIL_MODE" == install && "$command" =~ (apt-get.*[[:space:]]upgrade|apk[[:space:]]upgrade|dnf[[:space:]].*upgrade|yum[[:space:]].*update|pacman[[:space:]]-Su|pkg[[:space:]]upgrade) ]]; then
      QEMU_EXEC_OUTPUT='mock package installation failure'
      return 42
    fi
    if [[ "$FAIL_MODE" == mutation-timeout && "$command" =~ apt-get.*upgrade ]]; then
      QEMU_EXEC_OUTPUT='mock QGA APT command timed out while completion remained unknown'
      return 124
    fi
    if [[ "$FAIL_MODE" == mutation-interrupted && "$command" =~ apt-get.*upgrade ]]; then
      QEMU_EXEC_OUTPUT='mock QGA APT mutation was interrupted before completion was confirmed'
      return 143
    fi
    return 0
  }
  QEMU_GUEST_EXEC_DURABLE() {
    local command="$*" guest_rc=0
    QEMU_EXEC_STDOUT=''
    QEMU_EXEC_STDERR=''
    QEMU_EXEC_OUTPUT=''
    QEMU_EXEC_EXITCODE=0
    QEMU_EXEC_TRANSPORT_RC=0
    QEMU_EXEC_ERROR_CLASS=''
    if [[ "$FAIL_MODE" == mutation-qga-timeout && "$command" =~ apt-get.*upgrade ]]; then
      QEMU_EXEC_TRANSPORT_RC=1
      QEMU_EXEC_ERROR_CLASS=QGA_TIMEOUT
      QEMU_EXEC_OUTPUT='mock QGA timeout while guest APT command state remained unknown'
      return 0
    fi
    RUN_QEMU_COMMAND "$@" || guest_rc=$?
    QEMU_EXEC_OUTPUT="${QEMU_EXEC_OUTPUT:-}"
    QEMU_EXEC_EXITCODE="$guest_rc"
    return 0
  }
  pct() {
    case "$1" in
      list) printf 'VMID Status\n1200 stopped\n' ;;
      config) printf 'ostype: %s\n' "$GUEST_OS" ;;
      status) printf '%s\n' "${LXC_STATE:-status: running}" ;;
      exec)
        case "$*" in *hostname*) printf 'fixture-guest\n' ;; esac
        return 0
        ;;
    esac
  }
  qm() {
    case "$1" in
      config) printf 'ostype: l26\nname: fixture-guest\n' ;;
      guest)
        printf 'kernel-version: %s\nname: %s\n' "$GUEST_KERNEL" "$GUEST_OS"
        ;;
    esac
  }
  ssh() {
    case "$*" in
      *'uname -s'*) printf '%s\n' "$GUEST_KERNEL" ;;
      *'uname -v'*) printf '%s\n' "$GUEST_KERNEL" ;;
      *hostnamectl*) printf ' System: %s\n' "$GUEST_OS" ;;
      *) return 0 ;;
    esac
  }

  declare -gA UPDATE_PENDING_BEFORE=() UPDATE_PENDING_BEFORE_OPERATION_ID=()
  declare -gA PACKAGE_MUTATION_OPERATIONS=()
  declare -gA PACKAGE_MUTATION_KEYS=()
  declare -ga PACKAGE_MUTATION_TARGETS=()
  UPDATE_PENDING_BEFORE[1200]=0
  : > "$EVENTS"
  : > "$CHECK_LOG"
  printf '{"schema_version":1,"targets":[]}\n' > "$STATUS_MODEL_FILE"
  case "$manager" in
    apt) GUEST_OS='Debian GNU/Linux'; expected_refresh='apt-get -o DPkg::Lock::Timeout=60 update' ;;
    apk) GUEST_OS=Alpine; expected_refresh='apk update' ;;
    dnf) GUEST_OS=Fedora; expected_refresh='makecache --refresh' ;;
    yum) GUEST_OS=CentOS; expected_refresh='makecache' ;;
    pacman) GUEST_OS='Arch Linux' ;;
    pkg) GUEST_OS=FreeBSD; GUEST_KERNEL=FreeBSD; expected_refresh='pkg update' ;;
  esac
  if [[ "$kind" == lxc ]]; then
    case "$manager" in
      apk) GUEST_OS=alpine ;;
      dnf) GUEST_OS=fedora ;;
      yum) GUEST_OS=centos ;;
      pacman) GUEST_OS=archlinux ;;
    esac
  fi
  [[ "$manager" == pkg ]] || GUEST_KERNEL=Linux
  export LOCAL_FILES TEMP_STATE_DIR CHECK_SCRIPT STATUS_MODEL_SCRIPT STATUS_MODEL_FILE
  export STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE STATUS_MODEL_DIAGNOSTICS_FILE STATUS_MODEL_NODE
  export CONFIG_FILE TARGET_RUNTIME_FILE CLUSTER_TARGET_FILE INTERNAL_SSH_FILE QGA_EXEC_SCRIPT WINDOWS_UPDATE_FILE TAG_FILTER_FILE
  export APT_COUNT_SCRIPT APT_COUNT_SHELL_SCRIPT RPM_COUNT_SCRIPT PACKAGE_COUNT_SCRIPT CHECK_OUTPUT_FILE MAIL_OUTPUT_FILE
  export EVENTS CHECK_LOG FRESH_PACKAGE_COUNT BASELINE_CHECK_RC GUEST_OS GUEST_KERNEL
  export BASELINE_DIAGNOSTIC_CODE BASELINE_DIAGNOSTIC_RC BASELINE_CHECK_ERROR DEBUG

  if [[ "$kind" == lxc ]]; then
    if [[ "$stopped" == true ]]; then
      LXC_STATE='status: stopped'
      CONTAINERS=1200
      CONTAINER_UPDATE_START
      [[ "$LXC_STATE" == 'status: stopped' ]] || {
        echo "$case_name: stopped LXC was not restored to stopped state" >&2; return 1;
      }
    else
      if [[ "$failure" == baseline ]]; then
        UPDATE_CONTAINER 1200 >"$case_dir/update.stdout" 2>"$case_dir/update.stderr" || true
      else
        UPDATE_CONTAINER 1200 || true
      fi
    fi
  else
    if [[ "$transport" == ssh ]]; then
      touch "$LOCAL_FILES/VMs/1200"
      if [[ "$failure" == baseline ]]; then
        UPDATE_VM 1200 >"$case_dir/update.stdout" 2>"$case_dir/update.stderr" || true
      else
        UPDATE_VM 1200 || true
      fi
    else
      if [[ "$failure" == baseline ]]; then
        UPDATE_VM 1200 >"$case_dir/update.stdout" 2>"$case_dir/update.stderr" || true
      else
        UPDATE_VM 1200 || true
      fi
    fi
  fi

  if [[ "$failure" == refresh || "$failure" == baseline ]]; then
    [[ "$UPDATE_FAILURE" == true && "${RESULT_STATUS:-}" == failed ]] || {
      echo "$case_name: expected fail-closed baseline error" >&2; return 1;
    }
    if [[ "$failure" == refresh && "${RESULT_RC:-0}" -ne 41 ]]; then
      echo "$case_name: package-index refresh exit code was not preserved" >&2; return 1;
    fi
    if grep -Eq 'apt-get.*(dist-upgrade|upgrade)|apk upgrade|dnf -y upgrade|yum -y update|pacman -Su|pkg upgrade' "$EVENTS"; then
      echo "$case_name: package mutation ran without a validated baseline" >&2; return 1
    fi
    if [[ "$failure" == baseline ]]; then
      [[ "${RESULT_RC:-0}" -eq 96 ]] || {
        echo "$case_name: fail-closed baseline exit code changed" >&2; return 1;
      }
      [[ "$RESULT_MESSAGE" == *APT_INDEX_REFRESH_FAILED* && "$RESULT_MESSAGE" == *100* ]] || {
        echo "$case_name: index refresh failure phase/original exit code was not surfaced" >&2; return 1;
      }
      [[ "$RESULT_MESSAGE" != *user:token* ]] || {
        echo "$case_name: credential-bearing original error leaked into normal result" >&2; return 1;
      }
      grep -Fq 'PACKAGE_BASELINE_CHECK_FAILED' "$case_dir/update.stderr"
      grep -Fq 'https://[REDACTED]@example.invalid/repo' "$case_dir/update.stderr"
    fi
    return 0
  fi
  if [[ "$failure" == install ]]; then
    [[ "$UPDATE_FAILURE" == true && "${RESULT_STATUS:-}" == failed ]] || {
      echo "$case_name: installer failure was not reported" >&2; return 1;
    }
    [[ -z "$UPDATE_POST_CHECK_PENDING_TARGET" ]] || {
      echo "$case_name: failed package install queued a success finalizer" >&2; return 1;
    }
    return 0
  fi

  if [[ "$failure" == mutation-timeout || "$failure" == mutation-ssh-loss ||
    "$failure" == mutation-interrupted || "$failure" == mutation-qga-timeout ]]; then
    local mutation_key="$kind:1200"
    [[ -n "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$mutation_key]-}" ]] || {
      echo "$case_name: timed-out package mutation was not marked unresolved" >&2; return 1;
    }
    if [[ "$kind" == lxc ]]; then
      FINALIZE_GUEST_POST_UPDATE_STATUS 1200 ccontainer true 2>"$case_dir/finalizer.err" && {
        echo "$case_name: finalizer accepted an unverified mutation" >&2; return 1;
      }
    else
      FINALIZE_GUEST_POST_UPDATE_STATUS 1200 cvm true 2>"$case_dir/finalizer.err" && {
        echo "$case_name: finalizer accepted an unverified mutation" >&2; return 1;
      }
    fi
    ! grep -Fq 'post-check 1200' "$EVENTS" || {
      echo "$case_name: post-check ran while package mutation completion was unknown" >&2; return 1;
    }
    grep -Fq 'PACKAGE_MUTATION_COMPLETION_UNVERIFIED' "$case_dir/finalizer.err"
    case "$failure" in
      mutation-timeout) [[ "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$mutation_key]}" == *timeout:124 ]] ;;
      mutation-ssh-loss) [[ "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$mutation_key]}" == ssh-transport-lost:255 ]] ;;
      mutation-interrupted) [[ "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$mutation_key]}" == apt-command-interrupted:143 ]] ;;
      mutation-qga-timeout) [[ "${UPDATE_TARGET_APT_MUTATION_UNVERIFIED[$mutation_key]}" == qga-command-state-unknown:* ]] ;;
    esac
    return 0
  fi

  if [[ "$failure" == autoremove || "$failure" == autoclean ||
    "$failure" == autoremove-check || "$failure" == autoclean-check ]]; then
    local expected_rc=53 expected_step=autoremove
    [[ "$failure" == *autoclean* ]] && expected_rc=54 expected_step=autoclean
    [[ "$failure" != *-check ]] || POST_CHECK_RC=37
    if [[ "$kind" == lxc ]]; then
      FINALIZE_GUEST_POST_UPDATE_STATUS 1200 ccontainer true 2>"$case_dir/finalizer.err" || return 1
    else
      FINALIZE_GUEST_POST_UPDATE_STATUS 1200 cvm true 2>"$case_dir/finalizer.err" || return 1
    fi
    [[ "$UPDATE_FAILURE" == true && "${RESULT_STATUS:-}" == failed &&
      "${RESULT_RC:-0}" -eq "$expected_rc" && -z "$RESULT_CODE" ]] || {
      echo "$case_name: cleaning error was not retained as a failed update result" >&2; return 1;
    }
    grep -Fq 'post-check 1200' "$EVENTS" || {
      echo "$case_name: fresh post-update status check did not run after cleaning failure" >&2; return 1;
    }
    if [[ "$exit_on_error" == true ]]; then
      [[ "$UPDATE_ABORT_AFTER_CURRENT_TARGET" == true ]] || return 1
    else
      [[ "$UPDATE_ABORT_AFTER_CURRENT_TARGET" == false ]] || return 1
    fi
    grep -Eq 'apt-get.*(dist-upgrade|upgrade)' "$EVENTS" || {
      echo "$case_name: expected package upgrade did not precede cleaning failure" >&2; return 1;
    }
    if [[ "$expected_step" == autoremove ]]; then
      ! grep -Fq 'apt-get -o DPkg::Lock::Timeout=60 autoclean' "$EVENTS" || {
        echo "$case_name: autoclean ran after autoremove failed" >&2; return 1;
      }
    fi
    if [[ "$failure" == *-check ]]; then
      [[ "${RESULT_STATUS:-}" == failed && "${RESULT_RC:-0}" -eq "$expected_rc" ]] || return 1
      grep -Fq 'POST_UPDATE_STATUS_REFRESH_FAILED' "$case_dir/finalizer.err"
    fi
    return 0
  fi

  [[ "${UPDATE_PENDING_BEFORE[1200]-}" == "$fresh_count" ]] || {
    echo "$case_name: pending_before does not use the fresh count" >&2; return 1;
  }
  [[ "${UPDATE_PENDING_BEFORE_OPERATION_ID[1200]-}" == "op-$case_name" ]] || {
    echo "$case_name: baseline is not bound to the active operation" >&2; return 1;
  }
  [[ "$UPDATE_POST_CHECK_PENDING_TARGET" == 1200 ]] || {
    echo "$case_name: successful update did not queue its post-update check" >&2; return 1;
  }
  baseline_line=$(grep -n '^baseline ' "$EVENTS" | tail -n1 | cut -d: -f1)
  install_line=$(grep -nE 'apt-get.*(dist-upgrade|upgrade)|apk upgrade|dnf -y upgrade|yum -y update|pacman -Su|pkg upgrade' "$EVENTS" | head -n1 | cut -d: -f1)
  [[ -n "$baseline_line" && -n "$install_line" && "$baseline_line" -lt "$install_line" ]] || {
    echo "$case_name: baseline was not observed before installation" >&2; return 1;
  }
  if [[ -n "$expected_refresh" ]]; then
    refresh_line=$(grep -n "$expected_refresh" "$EVENTS" | head -n1 | cut -d: -f1)
    [[ -n "$refresh_line" && "$refresh_line" -lt "$baseline_line" ]] || {
      echo "$case_name: metadata refresh did not precede the baseline" >&2; return 1;
    }
  else
    ! grep -Fq 'pacman -Sy' "$EVENTS" || {
      echo "$case_name: pacman sync-only refresh risks a partial upgrade" >&2; return 1;
    }
  fi
  if [[ "$manager" == apk && "$kind" == lxc ]]; then
    grep -Fq 'apk_index_refreshed=true' "$EVENTS" || {
      echo 'LXC APK check attempted or failed to acknowledge duplicate index refresh' >&2; return 1;
    }
  fi
}

# Real UPDATE_CONTAINER / UPDATE_VM / UPDATE_VM_QEMU bodies with mocked
# commands cover the transports used by CLI, WebUI single/all, and cluster
# dispatch. Package baselines are taken after index metadata refresh.
if [[ "${UU_BASELINE_TEST_SCOPE:-all}" == apk ]]; then
  run_case lxc pct apk node1 2
  run_case lxc pct apk node2 0
  run_case vm ssh apk node2 2
  run_case vm qga apk node3 1
  run_case lxc pct apk node3 2 none true
  run_case vm ssh apk node2 2 baseline
  echo 'package-manager update baseline lifecycle: PASS (6 APK production-path fixtures)'
  exit 0
fi

run_case lxc pct apk node1 2
run_case lxc pct apk node2 0
run_case vm ssh apk node2 2
run_case vm qga apk node3 1
run_case lxc pct dnf node1 2
run_case lxc pct yum node2 1
run_case lxc pct pacman node1 2
run_case vm ssh dnf node2 2
run_case vm qga dnf node3 2
run_case vm ssh yum node2 2
run_case vm qga yum node3 2
run_case vm ssh pacman node2 2
run_case vm qga pacman node3 2
run_case vm ssh pkg node2 2
run_case vm qga pkg node3 2

# Exercise the full stopped-LXC lifecycle and production APK updater together.
# The updater owns the index refresh, then captures one fresh baseline; the
# baseline check must not perform a redundant second APK index refresh.
run_case lxc pct apk node3 2 none true
stopped_events="$WORK_DIR/lxc-pct-apk-node3-2-none-true/events"
! grep -Fq 'check index refresh' "$stopped_events"
! grep -Fq 'apk_index_refreshed=false' "$stopped_events"
grep -Fq 'apk_index_refreshed=true' "$stopped_events"
[[ $(grep -c '^baseline ' "$stopped_events") -eq 1 ]]
stopped_baseline_line=$(grep -n '^baseline ' "$stopped_events" | tail -n1 | cut -d: -f1)
stopped_install_line=$(grep -n 'apk upgrade' "$stopped_events" | head -n1 | cut -d: -f1)
[[ -n "$stopped_baseline_line" && -n "$stopped_install_line" &&
  "$stopped_baseline_line" -lt "$stopped_install_line" ]]

run_case lxc pct apk node1 2 refresh
run_case lxc pct dnf node1 2 refresh
run_case vm ssh yum node2 2 refresh
run_case vm qga pkg node3 2 refresh
run_case lxc pct apt node1 3 none
run_case vm ssh apt node2 3 install
for transport in pct ssh qga; do
  case "$transport" in
    pct)
      run_case lxc pct apt node2 3 autoremove false false
      run_case lxc pct apt node3 3 autoclean false true ;;
    ssh)
      run_case vm ssh apt node3 3 autoclean false true
      run_case vm ssh apt node2 3 autoremove false false ;;
    qga)
      run_case vm qga apt node2 3 autoremove-check false false
      run_case vm qga apt node3 3 autoclean false true ;;
  esac
done
run_case lxc pct apt node2 3 mutation-timeout
run_case vm ssh apt node2 3 mutation-ssh-loss
run_case vm qga apt node3 3 mutation-qga-timeout
run_case vm ssh apk node2 2 baseline
run_case vm qga apk node3 2 install

echo 'package-manager update baseline lifecycle: PASS (33 production-path fixtures)'
