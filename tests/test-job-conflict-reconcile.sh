#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/config"

sed '/^case "${1:-}" in$/,$d' "$ROOT_DIR/job-runner.sh" > "$WORK_DIR/job-runner-functions.sh"

cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == is-active ]]; then
  exit 1
fi
[[ "${1:-}" == show && $# -ge 2 ]] || exit 90
unit="$2"
printf '%s\n' "$unit" >> "$SYSTEMCTL_LOG"
case "$unit" in
  ultimate-updater-update-host-stopped)
    cat <<'DETAILS'
ActiveState=failed
LoadState=loaded
SubState=failed
MainPID=0
Result=signal
ExecMainCode=killed
ExecMainStatus=15
DETAILS
    ;;
  ultimate-updater-update-host-active)
    cat <<'DETAILS'
ActiveState=active
LoadState=loaded
SubState=running
MainPID=572
Result=success
ExecMainCode=unknown
ExecMainStatus=0
DETAILS
    ;;
  ultimate-updater-update-host-query-error)
    exit 1
    ;;
  ultimate-updater-update-host-grace)
    cat <<'DETAILS'
ActiveState=failed
LoadState=loaded
SubState=failed
MainPID=0
Result=signal
ExecMainCode=killed
ExecMainStatus=15
DETAILS
    ;;
  ultimate-updater-update-host-failed-pid)
    cat <<'DETAILS'
ActiveState=failed
LoadState=loaded
SubState=failed
MainPID=572
Result=signal
ExecMainCode=killed
ExecMainStatus=15
DETAILS
    ;;
  ultimate-updater-update-host-incomplete)
    cat <<'DETAILS'
ActiveState=failed
LoadState=loaded
SubState=failed
MainPID=0
Result=signal
ExecMainCode=killed
DETAILS
    ;;
  *)
    printf 'unexpected systemd unit: %s\n' "$unit" >&2
    exit 91
    ;;
esac
EOF
chmod 750 "$WORK_DIR/bin/systemctl"

make_state() {
  local name="$1" state="$2" started="$3" jobs="$WORK_DIR/$1/jobs" unit
  unit="ultimate-updater-update-host-$name"
  mkdir -p "$jobs"
  cat > "$jobs/$unit.state" <<EOF
schema_version=1
unit=$unit
target=host
state=$state
started_at=$started
finished_at=
exit_code=
type=update
message=
source=webui
interactive=false
EOF
}

run_conflict_check() {
  local name="$1" jobs="$WORK_DIR/$1/jobs"
  SYSTEMCTL_LOG="$jobs/systemctl.log" PATH="$WORK_DIR/bin:$PATH" \
    UU_JOB_STATE_DIR="$jobs" UU_LOCAL_FILES="$WORK_DIR/config" \
    UU_INTERNAL_SSH_FILE="$WORK_DIR/no-internal-ssh.sh" \
    UU_CLUSTER_TARGET_FILE="$WORK_DIR/no-cluster-target.sh" \
    UU_INTERACTIVE_RUNTIME_DIR="$WORK_DIR/$1/interactive" \
    RUNNER_FUNCTIONS="$WORK_DIR/job-runner-functions.sh" \
    bash -c '
      source "$RUNNER_FUNCTIONS"
      if conflict=$(running_job_conflict host); then
        printf "conflict\n%s\n" "$conflict"
      else
        result=$?
        [[ "$result" -eq 1 ]] || exit "$result"
        printf "clear\n"
      fi
    '
}

old_start=2026-12-05T15:40:55Z
make_state stopped running "$old_start"
run_conflict_check stopped > "$WORK_DIR/stopped.out"
grep -Fqx 'clear' "$WORK_DIR/stopped.out"
stopped_state="$WORK_DIR/stopped/jobs/ultimate-updater-update-host-stopped.state"
grep -Fqx 'state=interrupted' "$stopped_state"
grep -Fqx 'exit_code=143' "$stopped_state"
grep -Fq 'Result=signal' "$stopped_state"
grep -Fq 'MainPID=0' "$stopped_state"
grep -Fq 'ExecMainStatus=15' "$stopped_state"
grep -Fq 'signal exit 143' "$stopped_state"

make_state active running "$old_start"
run_conflict_check active > "$WORK_DIR/active.out"
grep -Fqx $'conflict\nhost\tultimate-updater-update-host-active' "$WORK_DIR/active.out"
grep -Fqx 'state=running' "$WORK_DIR/active/jobs/ultimate-updater-update-host-active.state"

make_state query-error running "$old_start"
run_conflict_check query-error > "$WORK_DIR/query-error.out"
grep -Fqx $'conflict\nhost\tultimate-updater-update-host-query-error' "$WORK_DIR/query-error.out"
grep -Fqx 'state=running' "$WORK_DIR/query-error/jobs/ultimate-updater-update-host-query-error.state"

make_state incomplete running "$old_start"
run_conflict_check incomplete > "$WORK_DIR/incomplete.out"
grep -Fqx $'conflict\nhost\tultimate-updater-update-host-incomplete' "$WORK_DIR/incomplete.out"
grep -Fqx 'state=running' "$WORK_DIR/incomplete/jobs/ultimate-updater-update-host-incomplete.state"

make_state failed-pid running "$old_start"
run_conflict_check failed-pid > "$WORK_DIR/failed-pid.out"
grep -Fqx $'conflict\nhost\tultimate-updater-update-host-failed-pid' "$WORK_DIR/failed-pid.out"
grep -Fqx 'state=running' "$WORK_DIR/failed-pid/jobs/ultimate-updater-update-host-failed-pid.state"

make_state grace running "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
run_conflict_check grace > "$WORK_DIR/grace.out"
grep -Fqx $'conflict\nhost\tultimate-updater-update-host-grace' "$WORK_DIR/grace.out"
grep -Fqx 'state=running' "$WORK_DIR/grace/jobs/ultimate-updater-update-host-grace.state"

make_state terminal interrupted "$old_start"
printf 'finished_at=2026-12-05T15:41:02Z\nexit_code=143\n' >> \
  "$WORK_DIR/terminal/jobs/ultimate-updater-update-host-terminal.state"
run_conflict_check terminal > "$WORK_DIR/terminal.out"
grep -Fqx 'clear' "$WORK_DIR/terminal.out"
grep -Fqx 'state=interrupted' "$WORK_DIR/terminal/jobs/ultimate-updater-update-host-terminal.state"
test ! -s "$WORK_DIR/terminal/jobs/systemctl.log"

grep -Fq "if conflict=\$(running_job_conflict \"\$target\"); then" "$ROOT_DIR/job-runner.sh"

printf 'job conflict reconciliation tests: PASS\n'
