#!/usr/bin/env bash
# Verify the production update-start lifecycle retries transient probes but
# never waits through a positively unsafe lifecycle observation.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
FUNCTIONS="$WORK_DIR/functions.sh"
: > "$FUNCTIONS"
extract_function() {
  local name="$1" source_file="$2"
  awk -v name="$name" '$0 ~ ("^" name "[[:space:]]*\\(\\) \\{") {copy=1} copy{print} copy && /^}/{exit}' \
    "$source_file" >> "$FUNCTIONS"
}
for function_name in GUEST_LIFECYCLE_TARGET_OPERATION_ID GUEST_LIFECYCLE_PROBE_OBSERVATION \
  GUEST_LIFECYCLE_PROBE_CLASSIFICATION GUEST_LIFECYCLE_PROBE_TRANSPORT \
  GUEST_LIFECYCLE_PROBE_MARKER GUEST_LIFECYCLE_SET_FAILURE_CLASS GUEST_LIFECYCLE_BEGIN; do
  extract_function "$function_name" "$ROOT_DIR/update.sh"
done
extract_function PROXMOX_GUEST_WAIT_READY "$ROOT_DIR/target-runtime.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
source "$1"
SCENARIO=$2 COUNT_FILE=$3
declare -a PACKAGE_MUTATION_TARGETS=()
declare -A PACKAGE_MUTATION_OPERATIONS=()
GUEST_LIFECYCLE_TARGET= GUEST_LIFECYCLE_KIND= GUEST_LIFECYCLE_ORIGINAL_STATE=
GUEST_LIFECYCLE_STARTED_BY_JOB=false GUEST_LIFECYCLE_BOOT_MARKER=
GUEST_LIFECYCLE_ERROR= GUEST_LIFECYCLE_ABORTED_TARGET=
sleep() { [[ "$1" == 2 ]]; }
GUEST_LIFECYCLE_PROBE() {
  local count
  count=$(<"$COUNT_FILE")
  count=$((count + 1))
  printf '%s\n' "$count" > "$COUNT_FILE"
  if [[ "$SCENARIO" == transient && "$count" -lt 3 ]]; then
    printf 'UU_GUEST_UNKNOWN|qga|temporary-timeout\n'
    return 44
  fi
  if [[ "$SCENARIO" == unsafe ]]; then
    printf 'UU_GUEST_UNSAFE|systemd|shutdown.target-active\n'
    return 41
  fi
  printf 'UU_GUEST_READY|systemd|fixture-boot-marker\n'
}
PROXMOX_TASK_GUARD_RECONCILE() { printf 'guard-reconcile %s\n' "$*" >> "$COUNT_FILE.log"; }
# This fixture isolates startup readiness; native template classification is
# exercised through the production entry points by test-proxmox-template-safety.
PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL() { return 0; }
GUEST_LIFECYCLE_BEGIN "$([[ "$SCENARIO" == unsafe ]] && printf vm || printf lxc)" 984 stopped true
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

: > "$WORK_DIR/count"
bash "$WORK_DIR/harness.sh" "$FUNCTIONS" transient "$WORK_DIR/count"
[[ "$(<"$WORK_DIR/count")" -eq 3 ]]
grep -Fq 'guard-reconcile lxc 984' "$WORK_DIR/count.log"

: > "$WORK_DIR/count"
if bash "$WORK_DIR/harness.sh" "$FUNCTIONS" unsafe "$WORK_DIR/count"; then
  echo 'an unsafe shutdown state passed startup readiness' >&2
  exit 1
else
  [[ "$?" -eq 41 ]]
fi
[[ "$(<"$WORK_DIR/count")" -eq 1 ]]

printf 'guest startup readiness retry tests: PASS\n'
