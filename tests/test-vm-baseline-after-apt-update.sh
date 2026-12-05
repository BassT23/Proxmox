#!/usr/bin/env bash
# A running VM must get a fresh pending_before after its apt index refresh, as
# an LXC does. Without it the count of the last check (possibly hours old) is
# used, and a VM that is upgraded is recorded as skipped with exit 10 and
# NO_UPDATES_AVAILABLE.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# Both Debian/Ubuntu VM paths (SSH and QEMU Guest Agent) refresh the baseline
# between "APT UPDATE" and "APT UPGRADE".
awk '
  index($0, "UPDATE_VM () {") == 1 { in_vm=1 }
  in_vm && /--- APT UPDATE ---/ { state="update"; seen++; next }
  in_vm && state == "update" && /VM_REFRESH_PENDING_BEFORE/ { state="refreshed"; ok++; next }
  in_vm && /--- APT UPGRADE ---/ { if (state != "refreshed") bad++; state="" }
  END { exit !(seen >= 2 && ok == seen && bad == 0) }
' "$ROOT_DIR/update.sh" || fail "a VM apt path does not refresh pending_before between APT UPDATE and APT UPGRADE"

awk '
  index($0, "VM_REFRESH_PENDING_BEFORE() {") == 1 { found=1 }
  found { print }
  found && $0 == "}" { exit }
' "$ROOT_DIR/update.sh" > "$WORK_DIR/helper.sh"
[[ -s "$WORK_DIR/helper.sh" ]] || fail "VM_REFRESH_PENDING_BEFORE not found in update.sh"
# shellcheck disable=SC1091
source "$WORK_DIR/helper.sh"

declare -A UPDATE_PENDING_BEFORE=()
CALLS=()
ERROR() { CALLS+=("ERROR"); }
RECORD_UPDATE_RESULT() { CALLS+=("RECORD:$1:$2:$3"); }
# shellcheck disable=SC2034  # read by the sourced helper
VM=815 ERROR_CODE="" ID="" NAME="" ERROR_MSG=""
UU_UPDATE_PENDING_BEFORE_TARGET="" UU_UPDATE_PENDING_BEFORE="stale"

# Fresh observation available: nothing is recorded, no error.
CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE() {
  UPDATE_PENDING_BEFORE["$1"]=1
  [[ "$2" == vm ]]
}
rc=0; VM_REFRESH_PENDING_BEFORE || rc=$?
[[ "$rc" -eq 0 ]] || fail "success path returned $rc"
[[ "${UPDATE_PENDING_BEFORE[815]}" == 1 ]] || fail "baseline not taken from the fresh observation"
[[ -z "$ERROR_CODE" && "${#CALLS[@]}" -eq 0 ]] || fail "success path must not report an error"

# Fresh observation fails: the old value must not survive, the run fails with 96.
CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE() { return 1; }
UPDATE_PENDING_BEFORE[815]=0
rc=0; VM_REFRESH_PENDING_BEFORE || rc=$?
[[ "$rc" -eq 96 ]] || fail "failure path returned $rc"
[[ -z "${UPDATE_PENDING_BEFORE[815]}" ]] || fail "stale baseline kept after a failed refresh"
[[ "$UU_UPDATE_PENDING_BEFORE_TARGET" == 815 && -z "$UU_UPDATE_PENDING_BEFORE" ]] || fail "controller handoff not cleared"
[[ "$ERROR_CODE" == 96 && "$ERROR_MSG" == PENDING_BEFORE_UNAVAILABLE* ]] || fail "error not reported"
[[ "${CALLS[*]}" == "RECORD:815:failed:96 ERROR" ]] || fail "unexpected calls: ${CALLS[*]}"

echo 'vm baseline after apt update tests: PASS'
