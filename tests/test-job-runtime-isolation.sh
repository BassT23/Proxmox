#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
release_remote_update="$WORK_DIR/release-remote-update"
release_update_200="$WORK_DIR/release-update-200"
release_update_140="$WORK_DIR/release-update-140"
release_failed_job="$WORK_DIR/release-failed-job"
release_check="$WORK_DIR/release-check"
cleanup() {
  : > "$release_remote_update" 2>/dev/null || true
  : > "$release_update_200" 2>/dev/null || true
  : > "$release_update_140" 2>/dev/null || true
  : > "$release_failed_job" 2>/dev/null || true
  : > "$release_check" 2>/dev/null || true
  local child
  for child in "${pid110:-}" "${pid113:-}" "${pid140:-}" "${pid200:-}" \
    "${pidremote:-}" "${pidcheck:-}" "${pidcheckfail:-}"; do
    [[ -z "$child" ]] || wait "$child" 2>/dev/null || true
  done
  rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$WORK_DIR/jobs" "$WORK_DIR/local"
cat > "$WORK_DIR/local/update.conf" <<EOF
LOG_FILE="$WORK_DIR/local/latest-update.log"
ERROR_LOG_FILE="$WORK_DIR/local/latest-error.log"
EOF

cat > "$WORK_DIR/update-fixture.sh" <<'UPDATE'
#!/usr/bin/env bash
set -euo pipefail
target=$1
printf 'target=%s\n' "$target" > "$UU_TEMP_STATE_DIR/var"
printf 'temp-target=%s\n' "$target" > "$UU_TEMP_STATE_DIR/temp"
printf 'exec-host=%s\n' "$target" > "$UU_TEMP_STATE_DIR/exec_host"
printf 'check-target=%s\n' "$target" > "$UU_CHECK_OUTPUT_FILE"
printf 'log-target=%s\n' "$target" > "$UU_JOB_LOG_FILE"
printf 'error-target=%s\n' "$target" > "$UU_JOB_ERROR_LOG_FILE"
printf 'status-records=%s\n' "$target" > "$UU_TEMP_STATE_DIR/post-update-status.records"
printf '0\n' > "$UU_TEMP_STATE_DIR/post-update-status.rc"
case "$target" in
  110) sleep 0.35 ;;
  113)
    printf 'snapshot-failure=%s\n' "$target" > "$UU_JOB_ERROR_LOG_FILE"
    while [[ ! -e "$UU_TEST_RELEASE_FAILED_JOB" ]]; do sleep 0.02; done
    exit 1
    ;;
  140) while [[ ! -e "$UU_TEST_RELEASE_UPDATE_140" ]]; do sleep 0.02; done ;;
  200) while [[ ! -e "$UU_TEST_RELEASE_UPDATE_200" ]]; do sleep 0.02; done ;;
  node-node2) while [[ ! -e "$UU_TEST_RELEASE_REMOTE_UPDATE" ]]; do sleep 0.02; done ;;
esac
UPDATE
chmod 0750 "$WORK_DIR/update-fixture.sh"

cat > "$WORK_DIR/check-fixture.sh" <<'CHECK'
#!/usr/bin/env bash
set -euo pipefail
target=${2:?check target required}
printf 'target=%s\n' "$target" > "$UU_TEMP_STATE_DIR/var"
printf 'temp-target=%s\n' "$target" > "$UU_TEMP_STATE_DIR/temp"
printf 'check-target=%s\n' "$target" > "$UU_CHECK_OUTPUT_FILE"
printf 'check-mail=%s\n' "$target" > "$UU_MAIL_OUTPUT_FILE"
printf 'check-meta=%s\n' "$target" > "$UU_TEMP_STATE_DIR/check.run-meta"
case "$target" in
  220) printf 'zero-target=%s\n' "$target" > "$UU_TEMP_STATE_DIR/check.zero-target" ;;
  221) printf 'hard-failure=%s\n' "$target" > "$UU_TEMP_STATE_DIR/check.hard-failure" ;;
esac
if [[ "$target" == 221 ]]; then
  while [[ ! -e "$UU_TEST_RELEASE_FAILED_JOB" ]]; do sleep 0.02; done
  exit 1
fi
while [[ ! -e "$UU_TEST_RELEASE_CHECK" ]]; do sleep 0.02; done
CHECK
chmod 0750 "$WORK_DIR/check-fixture.sh"

write_running_state() {
  local unit=$1 target=$2 type=$3
  cat > "$WORK_DIR/jobs/$unit.state" <<EOF
unit=$unit
target=$target
state=running
started_at=2026-12-08T00:00:00Z
finished_at=
exit_code=
message=
type=$type
interactive=false
EOF
}

run_update() {
  local unit=$1 target=$2
  UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
  UU_LOCAL_FILES="$WORK_DIR/local" \
  UU_UPDATE_CONFIG_FILE="$WORK_DIR/local/update.conf" \
  UU_STATUS_MODEL_FILE="$WORK_DIR/local/status.json" UU_TEST_RELEASE_REMOTE_UPDATE="$release_remote_update" \
  UU_TEST_RELEASE_UPDATE_200="$release_update_200" UU_TEST_RELEASE_UPDATE_140="$release_update_140" \
  UU_TEST_RELEASE_FAILED_JOB="$release_failed_job" \
    "$ROOT_DIR/job-runner.sh" run "$unit" "$target" "$WORK_DIR/update-fixture.sh"
}

run_check() {
  local unit=$1 target=$2
  UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
  UU_LOCAL_FILES="$WORK_DIR/local" \
  UU_UPDATE_CONFIG_FILE="$WORK_DIR/local/update.conf" \
  UU_STATUS_MODEL_FILE="$WORK_DIR/local/status.json" UU_TEST_RELEASE_CHECK="$release_check" \
  UU_TEST_RELEASE_FAILED_JOB="$release_failed_job" \
    "$ROOT_DIR/job-runner.sh" run-check "$unit" "$target" "$WORK_DIR/check-fixture.sh" target
}

unit110=ultimate-updater-update-110-isolation
unit113=ultimate-updater-update-113-isolation
unit140=ultimate-updater-update-140-isolation
unit200=ultimate-updater-update-200-isolation
unitremote=ultimate-updater-update-node-node2-isolation
unitcheck=ultimate-updater-check-220-isolation
unitcheckfail=ultimate-updater-check-221-isolation
write_running_state "$unit110" 110 update
write_running_state "$unit113" 113 update
write_running_state "$unit140" 140 update
write_running_state "$unit200" 200 update
write_running_state "$unitremote" node-node2 update
write_running_state "$unitcheck" 220 check
write_running_state "$unitcheckfail" 221 check

run_update "$unit110" 110 > "$WORK_DIR/110.out" 2>&1 & pid110=$!
run_update "$unit113" 113 > "$WORK_DIR/113.out" 2>&1 & pid113=$!
run_update "$unit140" 140 > "$WORK_DIR/140.out" 2>&1 & pid140=$!
run_update "$unit200" 200 > "$WORK_DIR/200.out" 2>&1 & pid200=$!
run_update "$unitremote" node-node2 > "$WORK_DIR/remote.out" 2>&1 & pidremote=$!
run_check "$unitcheck" 220 > "$WORK_DIR/check.out" 2>&1 & pidcheck=$!
run_check "$unitcheckfail" 221 > "$WORK_DIR/check-failed.out" 2>&1 & pidcheckfail=$!

runtime140="$WORK_DIR/jobs/runtime/$unit140"
runtime200="$WORK_DIR/jobs/runtime/$unit200"
runtimecheck="$WORK_DIR/jobs/runtime/$unitcheck"
runtimecheckfail="$WORK_DIR/jobs/runtime/$unitcheckfail"
runtime113="$WORK_DIR/jobs/runtime/$unit113"
for _ in {1..50}; do
  [[ -f "$runtime140/temp/var" && -f "$runtime200/temp/exec_host" &&
    -f "$WORK_DIR/jobs/runtime/$unitremote/temp/post-update-status.records" &&
    -f "$runtimecheck/temp/check.run-meta" && -f "$runtimecheckfail/temp/check.hard-failure" ]] && break
  sleep 0.02
done
[[ -d "$runtime140" && -d "$runtime200" && -d "$runtimecheck" && -d "$runtimecheckfail" ]]
grep -Fxq 'target=140' "$runtime140/temp/var"
grep -Fxq 'exec-host=200' "$runtime200/temp/exec_host"
grep -Fxq 'snapshot-failure=113' "$runtime113/error.log"
grep -Fxq 'status-records=node-node2' "$WORK_DIR/jobs/runtime/$unitremote/temp/post-update-status.records"
grep -Fxq 'zero-target=220' "$runtimecheck/temp/check.zero-target"
grep -Fxq 'check-meta=220' "$runtimecheck/temp/check.run-meta"
grep -Fxq 'hard-failure=221' "$runtimecheckfail/temp/check.hard-failure"
[[ ! -e "$runtimecheck/temp/check.hard-failure" ]]
[[ ! -e "$runtimecheckfail/temp/check.zero-target" ]]
[[ ! -e "$WORK_DIR/local/status.json.hard-failure" ]]
[[ ! -e "$WORK_DIR/local/status.json.zero-target" ]]

: > "$release_failed_job"
wait "$pid113" && { echo 'fixture 113 unexpectedly succeeded' >&2; exit 1; }
wait "$pidcheckfail" && { echo 'fixture 221 unexpectedly succeeded' >&2; exit 1; }
wait "$pid110"

[[ -d "$runtime140" && -d "$runtimecheck" ]]
grep -Fxq 'target=140' "$runtime140/temp/var"
grep -Fxq 'temp-target=140' "$runtime140/temp/temp"
grep -Fxq 'check-target=140' "$runtime140/check-output"
grep -Fxq 'log-target=140' "$runtime140/update.log"
grep -Fxq 'exec-host=140' "$runtime140/temp/exec_host"
grep -Fxq 'status-records=140' "$runtime140/temp/post-update-status.records"
grep -Fxq 'target=220' "$runtimecheck/temp/var"
grep -Fxq 'temp-target=220' "$runtimecheck/temp/temp"
grep -Fxq 'check-target=220' "$runtimecheck/check-output"
grep -Fxq 'check-mail=220' "$runtimecheck/mail-output"

: > "$release_remote_update"
wait "$pidremote"
: > "$release_update_200"
wait "$pid200"
: > "$release_update_140"
wait "$pid140"
: > "$release_check"
wait "$pidcheck"
for unit in "$unit110" "$unit113" "$unit140" "$unit200" "$unitremote" "$unitcheck" "$unitcheckfail"; do
  [[ ! -e "$WORK_DIR/jobs/runtime/$unit" ]] || {
    printf 'runtime directory leaked after terminal job: %s\n' "$unit" >&2
    exit 1
  }
done

grep -Fxq 'check-target=220' "$WORK_DIR/local/check-output"
grep -Fxq 'log-target=140' "$WORK_DIR/local/latest-update.log"
grep -Fxq 'error-target=140' "$WORK_DIR/local/latest-error.log"
grep -Fxq 'state=completed' "$WORK_DIR/jobs/$unit110.state"
grep -Fxq 'state=failed' "$WORK_DIR/jobs/$unit113.state"
grep -Fxq 'state=completed' "$WORK_DIR/jobs/$unit140.state"
grep -Fxq 'state=completed' "$WORK_DIR/jobs/$unitcheck.state"
grep -Fxq 'state=failed' "$WORK_DIR/jobs/$unitcheckfail.state"

echo 'per-unit concurrent update/check runtime isolation: PASS'
