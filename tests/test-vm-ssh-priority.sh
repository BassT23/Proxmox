#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$ROOT_DIR/internal-ssh.sh" "$WORK_DIR/internal-ssh.sh"

cat > "$WORK_DIR/internal-ssh.conf" <<'EOF'
schema_version=1

[vm:100]
host=192.0.2.100
user=root
port=22
enabled=true
EOF

# The inventory selector must include a VM that is configured only in the new
# internal SSH file, even when its QGA flag is absent.
awk '/^VM_CHECK_START \(\) \{/{copy=1} /^# VM Check$/{if(copy) exit} copy' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/vm-start.sh"
awk '/^CHECK_REMOTE_TARGET_PHASE\(\)/,/^}/' \
  "$ROOT_DIR/check-updates.sh" >> "$WORK_DIR/vm-start.sh"
awk '/^QGA_CONFIG_ENABLED\(\) \{/{copy=1} copy; copy && /^\}/{exit}' \
  "$ROOT_DIR/target-runtime.sh" > "$WORK_DIR/qga-functions.sh"
cat > "$WORK_DIR/selector-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD"
INTERNAL_SSH_CONFIG_FILE="$PWD/internal-ssh.conf"
ONLY="" EXCLUDED="" INITIAL_INVENTORY=true
STOPPED_VM=false PAUSED_VM=false RUNNING_VM=true VM_START_DELAY=0
STATUS_MODEL_NODE=test-node STATUS_MODEL_GUEST_NAME=""
SANITIZE_NUMBER() { printf '%s' "$1"; }
guest_id_matches() { return 1; }
qm() {
  case "$1" in
    list) printf 'VMID NAME STATUS\n100 pfsense running\n' ;;
    config) printf 'ostype: l26\nname: pfsense\n' ;;
    status) printf 'status: running\n' ;;
  esac
}
CHECK_VM() { printf 'check-vm:%s\n' "$1" > "$PWD/selector-result"; }
STATUS_MODEL_RECORD() { :; }
source "$PWD/internal-ssh.sh"
source "$PWD/qga-functions.sh"
CHECK_PROXMOX_GUEST_PREFLIGHT() {
  [[ "$1" == vm && "$2" == 100 ]] || return 90
  return 1
}
source "$PWD/vm-start.sh"
CHECK_RECONCILE_EXISTING_TASK() { CHECK_RECOVERED_TASK_ORIGINAL_STATE=running; CHECK_RECOVERED_TASK_BOOT_MARKER=''; return 0; }
VM_CHECK_START
grep -Fxq 'check-vm:100' "$PWD/selector-result"
HARNESS
chmod 750 "$WORK_DIR/selector-harness.sh"
(cd "$WORK_DIR" && bash selector-harness.sh)

# With SSH available, CHECK_VM must not invoke the QGA fallback.  FreeBSD/
# pfSense is checked through its native pkg tooling over the explicit SSH
# transport; hostnamectl is intentionally unavailable on this guest.
awk '/^CHECK_VM \(\) \{/{copy=1} /^CHECK_VM_QEMU \(\) \{/{if(copy) exit} copy' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-vm.sh"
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
  [[ "$1" == vm && "$2" == 100 ]] || return 90
  return 1
}
PREFLIGHT
cat > "$WORK_DIR/ssh-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD"
INTERNAL_SSH_CONFIG_FILE="$PWD/internal-ssh.conf"
INITIAL_INVENTORY=true RDU=false VM=100
CHECK_URL=example.invalid
STATUS_MODEL_NODE=test-node STATUS_MODEL_GUEST_NAME=""
GN='' BL='' CL=''
LOG="$PWD/ssh-result"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_RECONCILE_EXISTING_TASK() { CHECK_RECOVERED_TASK_ORIGINAL_STATE=running; CHECK_RECOVERED_TASK_BOOT_MARKER=''; return 0; }
SANITIZE_NUMBER() { printf '%s' "$1"; }
PRINT_UPDATE_SPLIT() { :; }
PRINT_UPDATE_TOTAL() { :; }
PACKAGE_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_PACKAGE_UPDATE_COUNTS() { IFS='|' read -r _ _ _ PACKAGE_COUNTS_TOTAL _ _ _ _ <<<"$1"; }
INTERNAL_SSH_USE_IDENTITY() { :; }
INTERNAL_SSH_RESOLVE_VM() { source "$PWD/internal-ssh.sh"; INTERNAL_SSH_RESOLVE vm "$1" "$2" "$3" "$4"; }
RUN_SSH_COMMAND() {
  printf 'ssh:%s\n' "$*" >> "$LOG"
  if [[ "$4" == : ]]; then
    printf 'UU_PACKAGE_COUNTS|ok|pkg|1|null|null|false\n'
    return 0
  fi
  [[ "$4" == hostnamectl ]] && printf 'System: FreeBSD\n'
  [[ "$4" == "uname -s" ]] && printf 'FreeBSD\n'
  [[ "$4" == "uname -v" ]] && printf 'FreeBSD ... pfSense ...\n'
  [[ "$4" == "pkg version -U -l '<'" ]] && printf 'pfSense-1.0 <\n'
  return 0
}
GUEST_INTERNET_PREFLIGHT_SSH() { return 0; }
CHECK_VM_QEMU() { printf 'qga-called\n' >> "$LOG"; return 1; }
STATUS_MODEL_RECORD() { printf 'record:%s\n' "$*" >> "$LOG"; }
qm() {
  case "$1" in
    config) printf 'ostype: l2\nname: pfsense\n' ;;
    guest) printf 'qga-called\n' >> "$LOG" ;;
  esac
}
source "$PWD/internal-ssh.sh"
source "$PWD/check-vm.sh"
CHECK_RECONCILE_EXISTING_TASK() { CHECK_RECOVERED_TASK_ORIGINAL_STATE=running; CHECK_RECOVERED_TASK_BOOT_MARKER=''; return 0; }
CHECK_VM 100
grep -Fq 'ssh:192.0.2.100 22 root true' "$LOG"
grep -Fq 'record:100 vm ssh true pfSense pkg 1 false updates_available' "$LOG"
if grep -Fq qga-called "$LOG"; then
  echo 'SSH-configured VM invoked QGA after SSH selection' >&2
  exit 1
fi
HARNESS
chmod 750 "$WORK_DIR/ssh-harness.sh"
(cd "$WORK_DIR" && bash ssh-harness.sh)

# A persisted override with enabled=false is a deliberate QGA fallback, not
# a failed VM check.  The disabled entry must not invoke SSH or return 1
# before CHECK_VM_QEMU gets a chance to perform the guest check.
cat > "$WORK_DIR/internal-ssh.conf" <<'EOF'
schema_version=1

[vm:100]
host=192.0.2.100
user=root
port=22
enabled=false
EOF
cat > "$WORK_DIR/disabled-ssh-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD"
INTERNAL_SSH_CONFIG_FILE="$PWD/internal-ssh.conf"
INITIAL_INVENTORY=false RDU=false VM=100 IP='' USER=root SSH_VM_PORT=22
CHECK_URL=example.invalid
STATUS_MODEL_NODE=test-node STATUS_MODEL_GUEST_NAME=""
LOG="$PWD/disabled-result"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_RECONCILE_EXISTING_TASK() { CHECK_RECOVERED_TASK_ORIGINAL_STATE=running; CHECK_RECOVERED_TASK_BOOT_MARKER=''; return 0; }
SANITIZE_NUMBER() { printf '%s' "$1"; }
INTERNAL_SSH_USE_IDENTITY() { :; }
INTERNAL_SSH_RESOLVE_VM() { source "$PWD/internal-ssh.sh"; INTERNAL_SSH_RESOLVE vm "$1" "$2" "$3" "$4"; }
RUN_SSH_COMMAND() { printf 'ssh-called\n' >> "$LOG"; return 1; }
CHECK_VM_QEMU() { printf 'qga-called\n' >> "$LOG"; return 0; }
STATUS_MODEL_RECORD() { :; }
qm() {
  case "$1" in
    config) printf 'ostype: l2\nname: pfsense\n' ;;
  esac
}
source "$PWD/internal-ssh.sh"
source "$PWD/check-vm.sh"
CHECK_VM 100
grep -Fxq 'qga-called' "$LOG"
if grep -Fxq 'ssh-called' "$LOG"; then
  echo 'disabled Internal SSH override unexpectedly invoked SSH' >&2
  exit 1
fi
HARNESS
chmod 750 "$WORK_DIR/disabled-ssh-harness.sh"
(cd "$WORK_DIR" && bash disabled-ssh-harness.sh)

# A configured but unavailable SSH transport must fall back to QGA. The SSH
# diagnostic is retained only if the QGA path also fails; a successful fallback
# is a successful check rather than an SSH failure.
cat > "$WORK_DIR/internal-ssh.conf" <<'EOF'
schema_version=1

[vm:100]
host=192.0.2.100
user=root
port=22
enabled=true
EOF
cat > "$WORK_DIR/fallback-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD"
INTERNAL_SSH_CONFIG_FILE="$PWD/internal-ssh.conf"
INITIAL_INVENTORY=false RDU=false VM=100
CHECK_URL=example.invalid
STATUS_MODEL_NODE=test-node STATUS_MODEL_GUEST_NAME=""
LOG="$PWD/fallback-result"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_RECONCILE_EXISTING_TASK() { CHECK_RECOVERED_TASK_ORIGINAL_STATE=running; CHECK_RECOVERED_TASK_BOOT_MARKER=''; return 0; }
SANITIZE_NUMBER() { printf '%s' "$1"; }
INTERNAL_SSH_USE_IDENTITY() { :; }
INTERNAL_SSH_RESOLVE_VM() { source "$PWD/internal-ssh.sh"; INTERNAL_SSH_RESOLVE vm "$1" "$2" "$3" "$4"; }
RUN_SSH_COMMAND() { printf 'ssh-called\n' >> "$LOG"; return 255; }
CHECK_VM_QEMU() { printf 'qga-called:%s\n' "${CHECK_SSH_FALLBACK_ERROR:-}" >> "$LOG"; return 0; }
STATUS_MODEL_RECORD() { printf 'record:%s\n' "$*" >> "$LOG"; }
qm() { [[ "$1" == config ]] && printf 'ostype: l2\nname: linux\n'; }
source "$PWD/internal-ssh.sh"
source "$PWD/check-vm.sh"
CHECK_VM 100
grep -Fq 'ssh-called' "$LOG"
grep -Fq 'qga-called:SSH connection failed' "$LOG"
HARNESS
chmod 750 "$WORK_DIR/fallback-harness.sh"
(cd "$WORK_DIR" && bash fallback-harness.sh)

# A reachable SSH login on a Windows VM uses the existing PowerShell/WUA
# commands over SSH.  The QGA path is not consulted after transport selection.
awk '/^CHECK_VM_QEMU_WINDOWS \(\) \{/{copy=1} /^# Output to file$/{if(copy) exit} copy' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/windows-function.sh"
cat > "$WORK_DIR/windows-ssh-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD"
INTERNAL_SSH_CONFIG_FILE="$PWD/internal-ssh.conf"
INITIAL_INVENTORY=false RDU=false VM=100
CHECK_URL=example.invalid
STATUS_MODEL_NODE=test-node STATUS_MODEL_GUEST_NAME=""
LOG="$PWD/windows-ssh-result"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_RECONCILE_EXISTING_TASK() { CHECK_RECOVERED_TASK_ORIGINAL_STATE=running; CHECK_RECOVERED_TASK_BOOT_MARKER=''; return 0; }
SANITIZE_NUMBER() { printf '%s' "$1"; }
INTERNAL_SSH_USE_IDENTITY() { :; }
INTERNAL_SSH_RESOLVE_VM() { source "$PWD/internal-ssh.sh"; INTERNAL_SSH_RESOLVE vm "$1" "$2" "$3" "$4"; }
RUN_SSH_COMMAND() {
  printf 'ssh-called:%s\n' "$*" >> "$LOG"
  [[ "${4:-}" == powershell.exe ]] && printf 'UU_WINDOWS|ok|0|false\n'
  return 0
}
timeout() {
  while [[ "${1:-}" == --kill-after=* ]]; do shift; done
  [[ "${1:-}" =~ ^[0-9]+$ ]] && shift
  "$@"
}
CHECK_VM_QEMU() { printf 'qga-called\n' >> "$LOG"; return 0; }
WINDOWS_POWERSHELL_ENCODE() { printf encoded; }
PRINT_UPDATE_SPLIT() { :; }
STATUS_MODEL_RECORD() { printf 'record:%s\n' "$*" >> "$LOG"; }
qm() {
  case "$1" in
    config) printf 'ostype: win10\nname: windows\n' ;;
    guest) printf 'qga-called\n' >> "$LOG" ;;
  esac
}
source "$PWD/internal-ssh.sh"
cat "$PWD/windows-function.sh" >> "$PWD/check-vm.sh"
source "$PWD/check-vm.sh"
CHECK_VM 100
grep -Fq 'ssh-called' "$LOG"
grep -Fq 'record:100 vm ssh true Windows windows-update 0 false ok' "$LOG"
if grep -Fq qga-called "$LOG"; then
  echo 'Windows SSH check invoked QGA after SSH selection' >&2
  exit 1
fi
if grep -Eq 'ssh-called:.* (true|uname|hostnamectl)( |$)' "$LOG"; then
  echo 'Windows SSH check used a POSIX guest probe' >&2
  exit 1
fi
HARNESS
chmod 750 "$WORK_DIR/windows-ssh-harness.sh"
(cd "$WORK_DIR" && bash windows-ssh-harness.sh)

# Windows without a usable SSH transport falls back to the existing QGA path
# before mutation.  This covers both an unreachable configured endpoint and a
# VM without an SSH profile.
cat > "$WORK_DIR/windows-qga-fallback-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
LOCAL_FILES="$PWD"
INTERNAL_SSH_CONFIG_FILE="$PWD/internal-ssh.conf"
INITIAL_INVENTORY=false RDU=false VM=100 IP='' USER=root SSH_VM_PORT=22
STATUS_MODEL_NODE=test-node STATUS_MODEL_GUEST_NAME=
LOG="$PWD/windows-qga-fallback-result"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
CHECK_RECONCILE_EXISTING_TASK() { CHECK_RECOVERED_TASK_ORIGINAL_STATE=running; CHECK_RECOVERED_TASK_BOOT_MARKER=''; return 0; }
SANITIZE_NUMBER() { printf '%s' "$1"; }
INTERNAL_SSH_USE_IDENTITY() { :; }
INTERNAL_SSH_RESOLVE_VM() { source "$PWD/internal-ssh.sh"; INTERNAL_SSH_RESOLVE vm "$1" "$2" "$3" "$4"; }
RUN_SSH_COMMAND() { printf 'ssh-called:%s\n' "$*" >> "$LOG"; return 255; }
CHECK_VM_QEMU() { printf 'qga-called:%s\n' "${CHECK_SSH_FALLBACK_ERROR:-}" >> "$LOG"; return 0; }
STATUS_MODEL_RECORD() { :; }
qm() { [[ "$1" == config ]] && printf 'ostype: win10\nname: windows\n'; }
source "$PWD/internal-ssh.sh"
cat "$PWD/windows-function.sh" >> "$PWD/check-vm.sh"
source "$PWD/check-vm.sh"
CHECK_VM 100
grep -Fq 'qga-called' "$LOG"
if [[ "${WINDOWS_NO_SSH:-false}" != true ]]; then
  grep -Fq 'ssh-called' "$LOG"
else
  if grep -Fq 'ssh-called' "$LOG"; then
    echo 'Windows VM without SSH profile unexpectedly attempted an SSH probe' >&2
    exit 1
  fi
fi
HARNESS
chmod 750 "$WORK_DIR/windows-qga-fallback-harness.sh"
(cd "$WORK_DIR" && bash windows-qga-fallback-harness.sh)
rm -f "$WORK_DIR/internal-ssh.conf"
rm -f "$WORK_DIR/windows-qga-fallback-result"
(cd "$WORK_DIR" && WINDOWS_NO_SSH=true bash windows-qga-fallback-harness.sh)

# With no SSH override, a reachable FreeBSD-shaped QGA uses the read-only pkg
# check and must not run the Linux /bin/true probe.
awk '/^CHECK_VM_QEMU \(\) \{/{copy=1} /^CHECK_VM_QEMU_WINDOWS \(\) \{/{if(copy) exit} copy' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-qemu.sh"
awk '/^CHECK_REMOTE_TARGET_PHASE\(\)/,/^}/' \
  "$ROOT_DIR/check-updates.sh" >> "$WORK_DIR/check-qemu.sh"
awk '/^GUEST_INTERNET_PREFLIGHT_COMMAND\(\)/,/^# Wait for bootup/' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/preflight-functions.sh"
cat > "$WORK_DIR/qga-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
VM=100 NAME=pfsense INITIAL_INVENTORY=true CHECK_URL=example.invalid STATUS_MODEL_NODE=test-node STATUS_MODEL_GUEST_NAME="" CONFIG_FILE=/dev/null RDU=false
LOG="$PWD/qga-result"
source "$PWD/retry-functions.sh"
source "$PWD/preflight-functions.sh"
SANITIZE_NUMBER() { printf '%s' "$1"; }
PRINT_UPDATE_SPLIT() { :; }
PRINT_UPDATE_TOTAL() { :; }
PACKAGE_COUNT_REMOTE_COMMAND() { printf ':'; }
PARSE_PACKAGE_UPDATE_COUNTS() { IFS='|' read -r _ _ _ PACKAGE_COUNTS_TOTAL _ _ _ _ <<<"$1"; }
GN='' BL='' CL=''
timeout() {
  while [[ "${1:-}" == --kill-after=* ]]; do shift; done
  [[ "${1:-}" =~ ^[0-9]+$ ]] && shift
  "$@"
}
qm() {
  case "$1" in
    agent) [[ "${QGA_FAIL:-false}" != true ]] ;;
    guest) printf '{"name":"FreeBSD","pretty-name":"pfSense","kernel-version":"FreeBSD pfSense"}\n' ;;
  esac
}
QEMU_GUEST_EXEC() {
  printf 'qga-exec:%s\n' "$*" >> "$LOG"
  QEMU_EXEC_STDERR=''
  QEMU_EXEC_TRANSPORT_RC=0
  QEMU_EXEC_EXITCODE=0
  if [[ "$*" == *'sh -c :'* ]]; then
    QEMU_EXEC_STDOUT='UU_PACKAGE_COUNTS|ok|pkg|1|null|null|false'
  elif [[ "$*" == *'pkg version -U -l <'* ]]; then
    QEMU_EXEC_STDOUT='pfSense-pkg-test <'
  else
    QEMU_EXEC_STDOUT='linux-probe-called'
  fi
  QEMU_EXEC_OUTPUT="$QEMU_EXEC_STDOUT"
}
STATUS_MODEL_RECORD() { printf 'record:%s\n' "$*" >> "$LOG"; }
source "$PWD/check-qemu.sh"
QEMU_GUEST_EXEC_READONLY() { QEMU_GUEST_EXEC "$@"; }
CHECK_VM_QEMU
grep -Fq 'qga-exec:100 --timeout 120 -- sh -c :' "$LOG" || { cat "$LOG" >&2; exit 1; }
grep -Fq 'record:100 vm qga true pfSense pkg 1 false updates_available' "$LOG" || { cat "$LOG" >&2; exit 1; }
if grep -Fq '/bin/true' "$LOG"; then
  echo 'FreeBSD QGA path executed Linux guest probe' >&2
  exit 1
fi
: > "$LOG"
QGA_FAIL=true
if CHECK_VM_QEMU; then
  echo 'unreachable QGA was not reported as an error' >&2
  exit 1
fi
grep -Fq 'record:100 vm qga false' "$LOG" || { cat "$LOG" >&2; exit 1; }
grep -Fq 'QGA_TRANSPORT' "$LOG" || { cat "$LOG" >&2; exit 1; }

# A pkg guest-exec failure is reported precisely.
: > "$LOG"
QGA_FAIL=false
QEMU_GUEST_EXEC() {
  QEMU_EXEC_STDOUT=''
  QEMU_EXEC_OUTPUT='pkg: command failed'
  QEMU_EXEC_TRANSPORT_RC=0
  QEMU_EXEC_EXITCODE=127
}
if CHECK_VM_QEMU; then
  echo 'pkg guest-exec failure was not reported' >&2
  exit 1
fi
grep -Fq 'QGA_GUEST_EXEC' "$LOG" || { cat "$LOG" >&2; exit 1; }

HARNESS
chmod 750 "$WORK_DIR/qga-harness.sh"
(cd "$WORK_DIR" && bash qga-harness.sh)

# The check path is independent from the write/update setting, while the
# existing update path remains gated by FREEBSD_UPDATES.
# shellcheck disable=SC2016 # this is a literal source-code assertion
freebsd_guard='KERNEL =~ FreeBSD && $FREEBSD_UPDATES == true'
grep -Fq "$freebsd_guard" "$ROOT_DIR/update.sh"
grep -Fq 'Free BSD skipped by user' "$ROOT_DIR/update.sh"

echo 'VM SSH priority and FreeBSD QGA safety tests: PASS'
