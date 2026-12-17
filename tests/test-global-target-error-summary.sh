#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/jobs/runtime/ultimate-updater-update-a" "$WORK_DIR/jobs/runtime/ultimate-updater-update-b"
: >"$WORK_DIR/jobs/runtime/ultimate-updater-update-a/error.log"
: >"$WORK_DIR/jobs/runtime/ultimate-updater-update-b/error.log"
printf 'pre-existing shared log sentinel\n' >"$WORK_DIR/shared-error.log"
cat >"$WORK_DIR/status.json" <<'JSON'
{"schema_version":1,"targets":[
 {"id":"110","type":"lxc","node":"node2","last_update":{"run_id":"ultimate-updater-update-a","status":"failed","exit_code":41,"error":{"code":"LIFECYCLE_UNSAFE_STATE","message":"sensitive command output must not be copied"}}},
 {"id":"external-a","type":"external","node":null,"error":{"code":"STALE_PREVIOUS_ERROR"},"last_update":{"run_id":"ultimate-updater-update-a","status":"failed","exit_code":43}},
 {"id":"111","type":"lxc","node":"node2","last_update":{"run_id":"ultimate-updater-update-old","status":"failed","exit_code":1}},
 {"id":"112","type":"lxc","node":"node2","last_update":{"run_id":"ultimate-updater-update-b","status":"failed","exit_code":7}}
]}
JSON

awk '/^append_global_target_failures_to_error_log\(\) \{/{copy=1} copy{print} copy && /^}/{exit}' \
  "$ROOT_DIR/job-runner.sh" >"$WORK_DIR/function.sh"
cat >>"$WORK_DIR/function.sh" <<'HARNESS'
JOB_STATE_DIR="$WORK_DIR/jobs"
STATUS_MODEL_FILE="$WORK_DIR/status.json"
valid_unit() { [[ "$1" =~ ^ultimate-updater-update-[A-Za-z0-9_.-]+$ ]]; }
job_runtime_dir() { printf '%s/runtime/%s\n' "$JOB_STATE_DIR" "$1"; }
append_global_target_failures_to_error_log ultimate-updater-update-a
append_global_target_failures_to_error_log ultimate-updater-update-b
HARNESS
UU_TEST_WORK="$WORK_DIR" bash -c 'WORK_DIR="$UU_TEST_WORK"; source "$WORK_DIR/function.sh"'

first_log="$WORK_DIR/jobs/runtime/ultimate-updater-update-a/error.log"
second_log="$WORK_DIR/jobs/runtime/ultimate-updater-update-b/error.log"
grep -Fq 'id=110 type=lxc node=node2 code=LIFECYCLE_UNSAFE_STATE exit_code=41' "$first_log"
grep -Fq 'id=external-a type=external node=unknown code=UPDATE_FAILED exit_code=43' "$first_log"
! grep -Fq 'STALE_PREVIOUS_ERROR' "$first_log"
! grep -Fq 'id=111' "$first_log"
! grep -Fq 'sensitive command output' "$first_log"
grep -Fq 'id=112 type=lxc node=node2 code=UPDATE_FAILED exit_code=7' "$second_log"
! grep -Fq 'id=110' "$second_log"
grep -Fxq 'pre-existing shared log sentinel' "$WORK_DIR/shared-error.log"

printf '%s\n' 'global target error summary isolation: PASS'
