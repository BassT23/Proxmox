#!/usr/bin/env bash
# Verify exact failed-unit cleanup only after its persistent result and journal
# are available. All systemd and journal commands are local fixture shims.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/jobs" "$WORK_DIR/systemd" "$WORK_DIR/logs"
export FIXTURE_SYSTEMD_DIR="$WORK_DIR/systemd" FIXTURE_LOG_DIR="$WORK_DIR/logs"
export FIXTURE_RESET_LOG="$WORK_DIR/reset.log" FIXTURE_PENDING_JOBS="$WORK_DIR/pending-jobs"
export FIXTURE_JOURNAL_FAILURE="$WORK_DIR/journal-failure"
export FIXTURE_RESET_FAILURE="$WORK_DIR/reset-failure"
touch "$FIXTURE_RESET_LOG"

cat > "$WORK_DIR/bin/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  show)
    unit=${2%.service}
    file="$FIXTURE_SYSTEMD_DIR/$unit.properties"
    [[ -f "$file" ]] || { printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\nMainPID=0\nResult=success\nExecMainCode=0\nExecMainStatus=0\nDescription=%s.service\n' "$unit"; exit 0; }
    if [[ "$*" == *' -p LoadState -p ActiveState -p MainPID' ]]; then
      sed -n '/^LoadState=/p;/^ActiveState=/p;/^MainPID=/p' "$file"
    else
      cat "$file"
    fi
    ;;
  list-jobs)
    unit=${@: -1}
    if [[ -f "$FIXTURE_PENDING_JOBS" ]] && grep -Fxq "$unit" "$FIXTURE_PENDING_JOBS"; then
      printf '1 start %s\n' "$unit"
    fi
    ;;
  reset-failed)
    unit=${2%.service}
    printf '%s\n' "$2" >> "$FIXTURE_RESET_LOG"
    [[ ! -e "$FIXTURE_RESET_FAILURE" ]] || exit 1
    printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\nMainPID=0\nResult=success\nExecMainCode=0\nExecMainStatus=0\nDescription=%s.service\n' \
      "$unit" > "$FIXTURE_SYSTEMD_DIR/$unit.properties"
    ;;
  is-active)
    [[ "$2" == --quiet ]] && unit=${3%.service} || unit=${2%.service}
    file="$FIXTURE_SYSTEMD_DIR/$unit.properties"
    [[ -f "$file" ]] && grep -Fxq 'ActiveState=active' "$file"
    ;;
  *) printf 'unexpected systemctl call: %s\n' "$*" >&2; exit 90 ;;
esac
SH
cat > "$WORK_DIR/bin/journalctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
unit=""
for arg in "$@"; do
  case "$arg" in
    --unit=*) unit=${arg#--unit=} ;;
    -u) shift; unit=${1:-} ;;
  esac
done
[[ -z "$unit" ]] && { printf 'journal unit missing\n' >&2; exit 2; }
[[ ! -e "$FIXTURE_JOURNAL_FAILURE" ]] || exit 1
unit=${unit%.service}
cat "$FIXTURE_LOG_DIR/$unit.log" 2>/dev/null || true
SH
chmod +x "$WORK_DIR/bin/systemctl" "$WORK_DIR/bin/journalctl"
export PATH="$WORK_DIR/bin:$PATH"

write_state() {
  local unit="$1" target="$2" state="$3" rc="$4" type="$5" message="${6:-fixture failure}"
  cat > "$WORK_DIR/jobs/$unit.state" <<STATE
schema_version=1
unit=$unit
target=$target
state=$state
started_at=2026-12-17T10:00:00Z
finished_at=2026-12-17T10:00:02Z
exit_code=$rc
type=$type
message=$message
source=webui
interactive=false
STATE
}

write_systemd() {
  local unit="$1" active="${2:-failed}" result="${3:-exit-code}" code="${4:-exited}" status="${5:-7}"
  local description="${6:-Ultimate Updater fixture}" pid="${7:-0}"
  cat > "$WORK_DIR/systemd/$unit.properties" <<PROPS
LoadState=loaded
ActiveState=$active
SubState=$([[ "$active" == failed ]] && printf failed || printf '%s' "$active")
MainPID=$pid
Result=$result
ExecMainCode=$code
ExecMainStatus=$status
Description=$description
PROPS
  printf 'fixture terminal output for %s\n' "$unit" > "$WORK_DIR/logs/$unit.log"
}

export UU_JOB_STATE_DIR="$WORK_DIR/jobs"
export UU_TARGET_RUNTIME_FILE="$WORK_DIR/absent-target-runtime.sh"
export UU_INTERNAL_SSH_FILE="$WORK_DIR/absent-internal-ssh.sh"
export UU_CLUSTER_TARGET_FILE="$WORK_DIR/absent-cluster-target.sh"

failed_update=ultimate-updater-update-110-fixture
failed_check=ultimate-updater-check-111-fixture
signal_job=ultimate-updater-update-113-signal-fixture
timeout_job=ultimate-updater-update-140-timeout-fixture
active_job=ultimate-updater-update-150-active-fixture
deactivating_job=ultimate-updater-update-151-deactivating-fixture
missing_log=ultimate-updater-check-160-missing-log-fixture
pending_job=ultimate-updater-update-allsystems-170-pending-fixture
incomplete_job=ultimate-updater-update-180-incomplete-fixture
missing_unit=ultimate-updater-update-181-missing-unit-fixture
reset_failure=ultimate-updater-check-182-reset-failure-fixture
successful_noop=ultimate-updater-update-190-noop-fixture
successful_update=ultimate-updater-update-192-success-fixture
foreign_unit=foreign-maintenance-failed.service

write_state "$failed_update" 110 failed 7 update
write_systemd "$failed_update" failed exit-code exited 7 'Ultimate Updater update for 110'
write_state "$failed_check" 111 failed 4 check 'Check failed'
sed -i 's/^started_at=.*/started_at=2026-12-17T09:00:00Z/; s/^finished_at=.*/finished_at=2026-12-17T09:00:02Z/' \
  "$WORK_DIR/jobs/$failed_check.state"
write_systemd "$failed_check" failed exit-code exited 4 'Ultimate Updater check for 111'
write_state "$signal_job" 113 interrupted 143 update 'systemd unit terminated by signal'
write_systemd "$signal_job" failed signal killed 15 'Ultimate Updater update for 113'
write_state "$timeout_job" 140 interrupted 1 update 'systemd unit timed out'
write_systemd "$timeout_job" failed timeout killed 15 'Ultimate Updater update for 140'
write_state "$active_job" 150 failed 7 update
write_systemd "$active_job" active exit-code exited 7 'Ultimate Updater update for 150' 4321
write_state "$deactivating_job" 151 failed 7 update
write_systemd "$deactivating_job" deactivating exit-code exited 7 'Ultimate Updater update for 151'
write_state "$missing_log" 160 failed 2 check
write_systemd "$missing_log" failed exit-code exited 2 'Ultimate Updater check for 160'
rm -f -- "$FIXTURE_LOG_DIR/$missing_log.log"
write_state "$pending_job" all-systems failed 9 update
write_systemd "$pending_job" failed exit-code exited 9 'Ultimate Updater update for all systems'
printf '%s\n' "$pending_job.service" > "$FIXTURE_PENDING_JOBS"
write_state "$incomplete_job" 180 failed '' update
write_systemd "$incomplete_job" failed exit-code exited 7
write_state "$missing_unit" 181 failed 7 update
rm -f -- "$FIXTURE_SYSTEMD_DIR/$missing_unit.properties"
write_state "$successful_noop" 190 skipped 10 update 'no package updates'
printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\nMainPID=0\nResult=success\nExecMainCode=0\nExecMainStatus=0\nDescription=%s.service\n' \
  "$successful_noop" > "$WORK_DIR/systemd/$successful_noop.properties"
write_state "$successful_update" 192 completed 0 update
printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\nMainPID=0\nResult=success\nExecMainCode=0\nExecMainStatus=0\nDescription=%s.service\n' \
  "$successful_update" > "$WORK_DIR/systemd/$successful_update.properties"
printf 'foreign fixture failure\n' > "$WORK_DIR/logs/foreign-maintenance-failed.log"

# Keep the handoff reference for the same failed job pending while its unit is
# removed. The worker state, workspace reference, and journal remain intact.
mkdir -p "$WORK_DIR/jobs/remote"
cat > "$WORK_DIR/jobs/remote/$failed_update.ref" <<'REF'
unit=ultimate-updater-update-110-fixture
target=110
owner_node=fixture-node
owner_host=192.0.2.10
port=22
registered_at=2026-12-17T10:00:00Z
status_refresh=pending
workspace=/tmp/ultimate-updater-update-node-110-100-1
operation_id=uu-op-20261217T100000000000000-1-1
status_scope=single
REF

# Cached reads are read-only snapshots and do not query or reset systemd units.
"$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/list.first"
[[ ! -s "$FIXTURE_RESET_LOG" ]]
grep -Fq "$failed_update"$'\t110\tfailed' "$WORK_DIR/list.first"

# The separate local maintenance action reconciles terminal units and applies
# the existing proof requirements without touching pending remote handoffs.
UU_MAX_COMPLETED_JOBS=100 "$ROOT_DIR/job-runner.sh" maintain-local-jobs
for unit in "$failed_update" "$failed_check" "$signal_job" "$timeout_job"; do
  grep -Fxq "$unit.service" "$FIXTURE_RESET_LOG"
done
for unit in "$active_job" "$deactivating_job" "$missing_log" "$pending_job" "$incomplete_job" "$missing_unit" "$successful_noop" "$successful_update"; do
  if grep -Fxq "$unit.service" "$FIXTURE_RESET_LOG"; then
    printf 'unsafe or unnecessary unit cleanup occurred: %s\n' "$unit" >&2
    exit 1
  fi
done

# Persisted history and journal output remain available after the failed unit
# is unloaded; cached reads stay read-only and do not reset anything again.
"$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/list.second"
[[ $(wc -l < "$FIXTURE_RESET_LOG") -eq 4 ]]
"$ROOT_DIR/job-runner.sh" show "$failed_update" > "$WORK_DIR/show"
grep -Fq "$failed_update"$'\t110\tfailed' "$WORK_DIR/show"
grep -Fq 'exit_code=7' "$WORK_DIR/jobs/$failed_update.state"
grep -Fxq 'unit_cleanup_verified=true' "$WORK_DIR/jobs/$failed_update.state"
grep -Fxq 'unit_cleanup_verified=true' "$WORK_DIR/jobs/$failed_check.state"
journalctl --unit="$failed_update.service" --no-pager --quiet -o cat > "$WORK_DIR/log"
grep -Fq "fixture terminal output for $failed_update" "$WORK_DIR/log"
grep -Fxq 'status_refresh=pending' \
  "$WORK_DIR/jobs/remote/$failed_update.ref"

# A later cached WebUI poll must still count a previously verified cleanup
# toward MAX_COMPLETED_JOBS even though systemd has unloaded the exact unit.
# An unresolved remote handoff remains protected outside that retention cap.
UU_MAX_COMPLETED_JOBS=1 "$ROOT_DIR/job-runner.sh" list > "$WORK_DIR/list.retention"
[[ ! -e "$WORK_DIR/jobs/$failed_check.state" ]]
[[ -f "$WORK_DIR/jobs/$failed_update.state" ]]
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/$failed_update.ref"
grep -Fq "fixture terminal output for $failed_check" \
  "$FIXTURE_LOG_DIR/$failed_check.log"
[[ $(wc -l < "$FIXTURE_RESET_LOG") -eq 4 ]]

# A reset failure leaves the exact unit and persisted result available; it is
# not retried as a success or otherwise rewritten by this code path.
write_state "$reset_failure" 182 failed 8 check
write_systemd "$reset_failure" failed exit-code exited 8 'Ultimate Updater check for 182'
touch "$WORK_DIR/reset-failure"
export FIXTURE_RESET_FAILURE="$WORK_DIR/reset-failure"
"$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/list.reset-failure"
[[ $(wc -l < "$FIXTURE_RESET_LOG") -eq 4 ]]
UU_MAX_COMPLETED_JOBS=100 "$ROOT_DIR/job-runner.sh" maintain-local-jobs
[[ $(wc -l < "$FIXTURE_RESET_LOG") -eq 5 ]]
grep -Fxq 'LoadState=loaded' "$FIXTURE_SYSTEMD_DIR/$reset_failure.properties"
grep -Fxq 'state=failed' "$WORK_DIR/jobs/$reset_failure.state"
grep -Fxq 'state=failed' "$WORK_DIR/jobs/$missing_unit.state"
if grep -Fq 'unit_cleanup_verified=true' "$WORK_DIR/jobs/$missing_unit.state"; then
  printf 'missing unit was incorrectly treated as a verified cleanup: %s\n' "$missing_unit" >&2
  exit 1
fi

# The cleanup contract is unit-scoped: never reset all failures, and never
# touch an unrelated failed service just because it is present in systemd.
! grep -Eq '^reset-failed$|^reset-failed[[:space:]]*$' "$FIXTURE_RESET_LOG"
! grep -Fq "$foreign_unit" "$FIXTURE_RESET_LOG"
printf '%s\n' 'terminal systemd unit cleanup and persistent job result tests: PASS'
