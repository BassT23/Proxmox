#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

sed -n '/^CHECK_VM_QEMU () /,/^}$/p' "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-vm-qemu.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
WORK_DIR=$1
VM=983
HOSTNAME=test-node
STATUS_MODEL_NODE=test-node
UU_REMOTE_TARGET_CHECK_DIAGNOSTICS=true
PHASES=()
RECORD=()

STATUS_MODEL_DIAGNOSTIC() { PHASES+=("$*"); }
CHECK_REMOTE_TARGET_PHASE() {
  local phase="$1" detail="${2:-}"
  PHASES+=("REMOTE_TARGET_CHECK_PHASE target=$VM phase=$phase${detail:+ $detail}")
}
STATUS_MODEL_RECORD() { RECORD=("$@"); }
timeout() {
  if [[ "$*" == *'qm guest cmd 983 get-osinfo'* ]]; then
    [[ "$*" == *'--kill-after=2s 15'* ]]
    return "${QGA_OSINFO_TIMEOUT_RC:-124}"
  fi
  if [[ "$*" == *'qm agent 983 ping'* ]]; then return 0; fi
  echo "unexpected timeout invocation: $*" >&2
  return 99
}
qm() {
  [[ "$*" == 'agent 983 ping' ]] || return 98
}
source "$WORK_DIR/check-vm-qemu.sh"

if CHECK_VM_QEMU; then
  echo 'a timed-out QGA OS-info request was accepted' >&2
  exit 1
else
  rc=$?
fi
[[ "$rc" -eq 1 ]]
[[ " ${PHASES[*]} " == *'REMOTE_TARGET_CHECK_PHASE target=983 phase=qga_osinfo_start timeout=15 '* ]]
[[ " ${PHASES[*]} " == *'REMOTE_TARGET_CHECK_PHASE target=983 phase=qga_osinfo_end rc=124 '* ]]
[[ " ${RECORD[*]} " == *'QGA_OSINFO_TIMEOUT'* ]]
[[ " ${RECORD[*]} " == *'QEMU Guest Agent OS information request timed out for VM 983'* ]]

QGA_OSINFO_TIMEOUT_RC=137
PHASES=()
RECORD=()
if CHECK_VM_QEMU; then
  echo 'a QGA OS-info request killed by timeout was accepted' >&2
  exit 1
else
  rc=$?
fi
[[ "$rc" -eq 1 ]]
[[ " ${PHASES[*]} " == *'REMOTE_TARGET_CHECK_PHASE target=983 phase=qga_osinfo_end rc=137 '* ]]
[[ " ${RECORD[*]} " == *'QGA_OSINFO_TIMEOUT'* ]]

echo 'QGA OS-info timeout is bounded and fail-closed: PASS'
HARNESS

chmod 750 "$WORK_DIR/harness.sh"
bash "$WORK_DIR/harness.sh" "$WORK_DIR"
