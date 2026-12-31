#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

# Run the real CHECK_CONTAINER function with a remote-wrapper-shaped LOCAL_FILES
# directory. The wrapper creates its root directory, but not temp/.
awk '/^CHECK_CONTAINER_FAILURE\(\)/{copy=1} /^## VM ##/{if(copy) exit} copy' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-container.sh"
awk '/^GUEST_INTERNET_PREFLIGHT_COMMAND\(\)/,/^# Wait for bootup/' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/preflight-functions.sh"
awk '/^UU_SHELL_QUOTE_POSIX\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" > "$WORK_DIR/retry-functions.sh"
awk '/^UU_CONNECTIVITY_PROBE_COMMAND\(\)/,/^}/; /^UU_CONNECTIVITY_CLASSIFY_FAILURE\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" >> "$WORK_DIR/retry-functions.sh"
awk '/^UU_RETRY_READONLY_PROBE\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" >> "$WORK_DIR/retry-functions.sh"
cat >> "$WORK_DIR/preflight-functions.sh" <<'PREFLIGHT'
CHECK_PROXMOX_GUEST_PREFLIGHT() {
  case "$1:$2" in
    lxc:200|lxc:230|lxc:211) return 1 ;;
    *) return 90 ;;
  esac
}
PREFLIGHT
cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD/remote-run"
mkdir -p "$LOCAL_FILES"
TEMP_STATE_DIR="$LOCAL_FILES/job-temp"
CHECK_TEMP_DIR="$TEMP_STATE_DIR/check"
mkdir -p "$CHECK_TEMP_DIR"
CONTAINER=200
RDU=false
STATUS_MODEL_NODE=node2
STATUS_MODEL_GUEST_NAME=smarthome-service
INITIAL_INVENTORY=false
CHECK_URL=example.invalid
EXE_FOR_INTERNET_CHECK=ping
STATUS_MODEL_RECORD_FILE="$PWD/records"
SANITIZE_NUMBER() { tr -cd '0-9' <<< "$1"; }
READ_APT_UPDATE_COUNTS() { SECURITY_APT_UPDATES=0; NORMAL_APT_UPDATES=0; }
PARSE_APT_UPDATE_COUNTS() { SECURITY_APT_UPDATES=0; NORMAL_APT_UPDATES=0; APT_COUNTS_TOTAL=0; }
APT_COUNT_REMOTE_COMMAND() { printf ':'; }
RPM_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_RPM_UPDATE_COUNTS() { RPM_COUNTS_TOTAL=0; }
PACKAGE_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_PACKAGE_UPDATE_COUNTS() { PACKAGE_COUNTS_TOTAL=0; }
cluster_target_guest_name() { printf 'smarthome-service\n'; }
STATUS_MODEL_RECORD() { printf '%s\n' "$*" >> "$STATUS_MODEL_RECORD_FILE"; }
STATUS_MODEL_DIAGNOSTIC() { :; }
RUN_PCT_COMMAND() {
  local id="$1"; shift
  [[ "$id" == 200 ]]
  [[ "${1:-}" == hostname ]] && printf 'smarthome-service\n'
  if [[ "${1:-}" == sh && "${2:-}" == -c && "${3:-}" == "cat /etc/os-release" ]]; then
    printf 'ID=debian\nVERSION_ID="12"\nPRETTY_NAME="Debian GNU/Linux 12 (bookworm)"\n'
  fi
  return 0
}
pct() {
  [[ "$1" == config && "$2" == 200 ]]
  printf 'ostype: unsupported\n'
}
source "$PWD/check-container.sh"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_CONTAINER 200
test -f "$CHECK_TEMP_DIR/temp"
grep -Fq '200 lxc pct true Debian GNU/Linux 12 (bookworm)' "$STATUS_MODEL_RECORD_FILE"
HARNESS
chmod 750 "$WORK_DIR/harness.sh"
(cd "$WORK_DIR" && bash harness.sh)

# Match the shell parameter syntax literally in the source assertion.
# shellcheck disable=SC2016
grep -Fq 'mkdir -p -- "$CHECK_TEMP_DIR"' "$ROOT_DIR/check-updates.sh"
echo 'remote LXC single-check temp-directory regression: PASS'

# A guest hostname is display metadata. If pct exec hostname fails but the
# Proxmox config is readable, the package check must still proceed.
cat > "$WORK_DIR/hostname-fallback.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD/remote-run"
mkdir -p "$LOCAL_FILES"
TEMP_STATE_DIR="$LOCAL_FILES/job-temp"
CHECK_TEMP_DIR="$TEMP_STATE_DIR/check"
mkdir -p "$CHECK_TEMP_DIR"
CONTAINER=230
RDU=false
STATUS_MODEL_NODE=node2
STATUS_MODEL_GUEST_NAME=tasmota
INITIAL_INVENTORY=false
CHECK_URL=example.invalid
EXE_FOR_INTERNET_CHECK=ping
STATUS_MODEL_RECORD_FILE="$PWD/hostname-records"
YL='' CL=''
SANITIZE_NUMBER() { tr -cd '0-9' <<< "$1"; }
READ_APT_UPDATE_COUNTS() { SECURITY_APT_UPDATES=0; NORMAL_APT_UPDATES=0; }
PARSE_APT_UPDATE_COUNTS() { SECURITY_APT_UPDATES=0; NORMAL_APT_UPDATES=0; APT_COUNTS_TOTAL=0; }
APT_COUNT_REMOTE_COMMAND() { printf ':'; }
RPM_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_RPM_UPDATE_COUNTS() { RPM_COUNTS_TOTAL=0; }
PACKAGE_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_PACKAGE_UPDATE_COUNTS() { PACKAGE_COUNTS_TOTAL=0; }
cluster_target_guest_name() { printf 'tasmota\n'; }
STATUS_MODEL_RECORD() { printf '%s\n' "$*" >> "$STATUS_MODEL_RECORD_FILE"; }
STATUS_MODEL_DIAGNOSTIC() { :; }
RUN_PCT_COMMAND() {
  local id="$1"; shift
  [[ "$id" == 230 ]]
  if [[ "${1:-}" == hostname ]]; then
    return 1
  fi
  if [[ "${1:-}" == sh && "${2:-}" == -c && "${3:-}" == *ping* ]]; then
    return 0
  fi
  if [[ "${1:-}" == bash && "${2:-}" == -c && "${3:-}" == : ]]; then
    return 0
  fi
  if [[ "${1:-}" == bash && "${2:-}" == -c && "${3:-}" == "apt-get update" ]]; then
    return 0
  fi
  return 1
}
pct() {
  [[ "$1" == config && "$2" == 230 ]]
  printf 'ostype: debian\nhostname: tasmota\n'
}
source "$PWD/check-container.sh"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_CONTAINER 230
grep -Fq '230 lxc pct true debian' "$STATUS_MODEL_RECORD_FILE"
! grep -Fq 'CHECK_COMMAND_FAILED' "$STATUS_MODEL_RECORD_FILE"
HARNESS
chmod 750 "$WORK_DIR/hostname-fallback.sh"
(cd "$WORK_DIR" && bash hostname-fallback.sh)
echo 'remote LXC hostname fallback: PASS'

# A reachable guest with a broken repository must retain the APT failure
# classification instead of being mistaken for a connectivity failure.
cat > "$WORK_DIR/apt-failure.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD/remote-run"
mkdir -p "$LOCAL_FILES"
TEMP_STATE_DIR="$LOCAL_FILES/job-temp"
CHECK_TEMP_DIR="$TEMP_STATE_DIR/check"
mkdir -p "$CHECK_TEMP_DIR"
CONTAINER=211
RDU=false
STATUS_MODEL_NODE=node2
STATUS_MODEL_GUEST_NAME=iobroker
INITIAL_INVENTORY=false
CHECK_URL=example.invalid
EXE_FOR_INTERNET_CHECK=ping
STATUS_MODEL_RECORD_FILE="$PWD/apt-failure-records"
YL='' CL=''
SANITIZE_NUMBER() { tr -cd '0-9' <<< "$1"; }
READ_APT_UPDATE_COUNTS() { SECURITY_APT_UPDATES=0; NORMAL_APT_UPDATES=0; }
PARSE_APT_UPDATE_COUNTS() { SECURITY_APT_UPDATES=0; NORMAL_APT_UPDATES=0; APT_COUNTS_TOTAL=0; }
APT_COUNT_REMOTE_COMMAND() { printf ':'; }
RPM_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_RPM_UPDATE_COUNTS() { RPM_COUNTS_TOTAL=0; }
PACKAGE_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_PACKAGE_UPDATE_COUNTS() { PACKAGE_COUNTS_TOTAL=0; }
cluster_target_guest_name() { printf 'iobroker\n'; }
STATUS_MODEL_RECORD() { printf '%s\n' "$*" >> "$STATUS_MODEL_RECORD_FILE"; }
STATUS_MODEL_DIAGNOSTIC() { :; }
RUN_PCT_COMMAND() {
  local id="$1"; shift
  [[ "$id" == 211 ]]
  if [[ "${1:-}" == hostname ]]; then
    printf 'iobroker\n'
    return 0
  fi
  if [[ "${1:-}" == sh && "${2:-}" == -c && "${3:-}" == *ping* ]]; then
    return 0
  fi
  if [[ "${1:-}" == sh && "${2:-}" == -c && "${3:-}" == "cat /etc/os-release" ]]; then
    printf 'ID=debian\nVERSION_ID="12"\nPRETTY_NAME="Debian GNU/Linux 12 (bookworm)"\n'
    return 0
  fi
  return 1
}
pct() {
  [[ "$1" == config && "$2" == 211 ]]
  printf 'ostype: debian\n'
}
source "$PWD/check-container.sh"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_CONTAINER 211 || true
grep -Fq 'APT_COUNT_COMMAND_FAILED' "$STATUS_MODEL_RECORD_FILE" || {
  cat "$STATUS_MODEL_RECORD_FILE" >&2
  exit 1
}
grep -Fq 'APT package check command failed for LXC 211' "$STATUS_MODEL_RECORD_FILE" || {
  cat "$STATUS_MODEL_RECORD_FILE" >&2
  exit 1
}
! grep -Fq 'CONNECTIVITY_FAILED' "$STATUS_MODEL_RECORD_FILE"
HARNESS
chmod 750 "$WORK_DIR/apt-failure.sh"
(cd "$WORK_DIR" && bash apt-failure.sh)
echo 'remote LXC APT failure classification: PASS'
