#!/usr/bin/env bash
# Verify a proven empty internal cluster selection becomes a real skipped job
# and cannot trigger post-update checks or remote reconciliation.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^global_selection_noop_marker_valid\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/job-runner.sh" > "$WORK_DIR/functions.sh"
awk '/^run_global_job\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/job-runner.sh" >> "$WORK_DIR/functions.sh"
awk '/^UPDATE_FINAL_RC\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"

cat > "$WORK_DIR/update.sh" <<'UPDATE'
#!/usr/bin/env bash
set -euo pipefail
UPDATE_WARNING_RC=10
UPDATE_SELECTION_NOOP=true
USE_INTERNAL_TARGET_SELECTION=true
UPDATE_FAILURE=false
SAFETY_FAILURE=false
REMOTE_TARGET_DISPATCHED=false
UPDATE_RESULT_RECORDED=false
source "$UPDATE_FINAL_FUNCTIONS"
if UPDATE_FINAL_RC 0; then exit 0; else exit $?; fi
UPDATE
chmod 0755 "$WORK_DIR/update.sh"

cat > "$WORK_DIR/run.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
WORK_DIR=$1
source "$WORK_DIR/functions.sh"
JOB_STATE_DIR="$WORK_DIR/jobs"
STATUS_MODEL_FILE="$WORK_DIR/status.json"
UPDATE_WARNING_RC=10
UPDATE_UNSUPPORTED_RC=21
UU_JOB_WORK_DIR="$JOB_STATE_DIR/runtime/ultimate-updater-update-global-empty"
UU_JOB_RUNTIME_MANAGED=true
UPDATE_FINAL_FUNCTIONS="$WORK_DIR/functions.sh"
export UU_JOB_WORK_DIR UU_JOB_RUNTIME_MANAGED UPDATE_FINAL_FUNCTIONS
CHECK_CLI="$WORK_DIR/check-cli"
mkdir -p "$JOB_STATE_DIR/runtime" "$UU_JOB_WORK_DIR"
printf '{"schema_version":1,"targets":[]}\n' > "$STATUS_MODEL_FILE"
unit=ultimate-updater-update-global-empty
file="$JOB_STATE_DIR/$unit.state"
printf 'unit=%s\ntarget=all-systems\nstarted_at=2026-12-10T09:00:00Z\n' "$unit" > "$file"
printf '#!/usr/bin/env bash\ntouch %q\n' "$WORK_DIR/check-called" > "$CHECK_CLI"
chmod 0755 "$CHECK_CLI"

valid_unit() { [[ "$1" =~ ^ultimate-updater-update-[A-Za-z0-9_.-]+$ ]]; }
valid_global_target() { [[ "$1" == all-systems ]]; }
job_runtime_dir() { printf '%s/runtime/%s\n' "$JOB_STATE_DIR" "$1"; }
state_file() { printf '%s/%s.state\n' "$JOB_STATE_DIR" "$1"; }
state_value() { sed -n "s/^$2=//p" "$1" | head -n 1; }
now() { printf '2026-12-10T09:05:00Z'; }
cancel_requested() { return 1; }
trace_external_event() { :; }
list_jobs() { touch "$WORK_DIR/list-called"; }
apply_pre_update_counts() { :; }
send_update_notification() { :; }
cleanup_interactive_runtime() { :; }
write_state() {
  printf 'unit=%s\ntarget=%s\nstate=%s\nstarted_at=%s\nfinished_at=%s\nexit_code=%s\nmessage=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" > "$WORK_DIR/result.state"
}

if run_global_job "$unit" "$WORK_DIR/update.sh"; then rc=0; else rc=$?; fi
printf 'rc=%s\n' "$rc" > "$WORK_DIR/rc"
HARNESS
chmod 0755 "$WORK_DIR/run.sh"

"$WORK_DIR/run.sh" "$WORK_DIR"
grep -Fxq 'rc=10' "$WORK_DIR/rc"
grep -Fxq 'state=skipped' "$WORK_DIR/result.state"
grep -Fxq 'message=cluster update skipped; no targets selected' "$WORK_DIR/result.state"
test ! -e "$WORK_DIR/check-called"
test ! -e "$WORK_DIR/list-called"
test -f "$WORK_DIR/jobs/runtime/ultimate-updater-update-global-empty/cluster-selection-noop"

echo 'cluster empty-selection job regression: PASS'
