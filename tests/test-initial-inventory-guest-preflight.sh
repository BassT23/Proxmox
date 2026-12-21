#!/bin/bash
# shellcheck disable=SC2016
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^GUEST_INTERNET_PREFLIGHT_COMMAND\(\)/,/^# Wait for bootup/' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/preflight-functions.sh"
awk '/^UU_SHELL_QUOTE_POSIX\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" > "$WORK_DIR/retry-functions.sh"
awk '/^UU_CONNECTIVITY_PROBE_COMMAND\(\)/,/^}/; /^UU_CONNECTIVITY_CLASSIFY_FAILURE\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" >> "$WORK_DIR/retry-functions.sh"
awk '/^UU_RETRY_READONLY_PROBE\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" >> "$WORK_DIR/retry-functions.sh"
awk '/^# Container Check$/,/^## VM ##/' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/container-functions.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail

LOG_FILE=${LOG_FILE:?}
LOCAL_FILES="$PWD"
TEMP_STATE_DIR="$LOCAL_FILES/temp"
CHECK_TEMP_DIR="$TEMP_STATE_DIR/check"
mkdir -p "$CHECK_TEMP_DIR"
INITIAL_INVENTORY=true
RDU=false
CHECK_URL=example.invalid
EXE_FOR_INTERNET_CHECK=ping
STATUS_MODEL_NODE=test-node
STATUS_MODEL_GUEST_NAME=fixture-912
BL='' OR='' RD='' GN='' CL=''
ONLY=''
EXCLUDED=''

record() { printf '%s\n' "$*" >> "$LOG_FILE"; }
STATUS_MODEL_RECORD() { record "status $*"; }
SANITIZE_NUMBER() { printf '%s' "$1"; }
cluster_target_guest_name() { printf 'fixture-912\n'; }
CHECK_CONTAINER_FAILURE() { record "failure $*"; return 1; }
CHECK_PROXMOX_GUEST_PREFLIGHT() { PROXMOX_GUEST_TEMPLATE_STATE=normal; return 1; }

pct() {
  case "${1:-}" in
    config) printf 'ostype: debian\n' ;;
    *) return 0 ;;
  esac
}

RUN_PCT_COMMAND() {
  record "pct-exec $*"
  if [[ "$*" == *'ping'* ]]; then
    printf 'UU_CONNECTIVITY_PROBE|started\nUU_CONNECTIVITY_PROBE|finished|1\n'
    return 1
  fi
  if [[ "$*" == *'hostname'* ]]; then
    printf 'guest\n'
    return 0
  fi
  record 'PACKAGE_MANAGER_CALLED'
  return 1
}

source "$1/retry-functions.sh"
source "$1/preflight-functions.sh"
source "$1/container-functions.sh"
CHECK_CONTAINER 912 || true

grep -Fq 'status 912 lxc pct true' "$LOG_FILE"
grep -Fq 'CONNECTIVITY_FAILED' "$LOG_FILE"
if grep -Fq 'PACKAGE_MANAGER_CALLED' "$LOG_FILE"; then
  echo 'package manager was called after failed guest preflight' >&2
  exit 1
fi

# Normal checks preserve the first connectivity failure and do not continue
# into the package manager with a misleading apt error.
: > "$LOG_FILE"
INITIAL_INVENTORY=false
CHECK_CONTAINER 912 || true
grep -Fq 'CONNECTIVITY_FAILED' "$LOG_FILE"
if grep -Fq 'PACKAGE_MANAGER_CALLED' "$LOG_FILE"; then
  echo 'package manager was called after failed guest preflight' >&2
  exit 1
fi
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

(cd "$WORK_DIR"; LOG_FILE="$WORK_DIR/commands.log" bash "$WORK_DIR/harness.sh" "$WORK_DIR")

grep -Fq 'case "${UU_JOB_SOURCE:-}" in' "$ROOT_DIR/check-updates.sh"
grep -Fq 'remote_status_env=" UU_JOB_SOURCE=${UU_JOB_SOURCE} REMOTE_JOB_SOURCE=${UU_JOB_SOURCE}$remote_status_env"' "$ROOT_DIR/check-updates.sh"
grep -Fq 'REMOTE_INITIAL_INVENTORY=true' "$ROOT_DIR/check-updates.sh"
grep -Fq 'UU_SCHEDULED_CHECK=true' "$ROOT_DIR/check-updates.sh"
grep -Fq 'GUEST_INTERNET_PREFLIGHT_PCT' "$ROOT_DIR/check-updates.sh"
grep -Fq 'RUN_PCT_COMMAND "$1" sh -c "$command"' "$ROOT_DIR/check-updates.sh"
grep -Fq 'GUEST_INTERNET_PREFLIGHT_SSH' "$ROOT_DIR/check-updates.sh"
grep -Fq 'GUEST_INTERNET_PREFLIGHT_QGA' "$ROOT_DIR/check-updates.sh"

printf '%s\n' 'initial inventory remote context and guest preflight tests: PASS'
