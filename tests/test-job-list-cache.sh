#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/jobs/remote" "$WORK_DIR/bin"
export FIXTURE_MAINTENANCE_LOG="$WORK_DIR/maintenance-calls.log"
export FIXTURE_UNEXPECTED_CALLS="$WORK_DIR/unexpected-calls.log"
export FIXTURE_SYSTEMCTL_ACTIVE="$WORK_DIR/systemctl-active"
export FIXTURE_SYSTEMCTL_OVERLAP="$WORK_DIR/systemctl-overlap"

# Cached list reads must not query local systemd/journald or any remote node.
cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
if [[ "${FIXTURE_MAINTENANCE_RUN:-false}" == true ]]; then
  if ! mkdir "$FIXTURE_SYSTEMCTL_ACTIVE" 2>/dev/null; then
    : > "$FIXTURE_SYSTEMCTL_OVERLAP"
  fi
  printf 'systemctl %s\n' "$*" >> "$FIXTURE_MAINTENANCE_LOG"
  sleep 0.05
  rmdir "$FIXTURE_SYSTEMCTL_ACTIVE" 2>/dev/null || true
else
  printf 'systemctl %s\n' "$*" >> "$FIXTURE_UNEXPECTED_CALLS"
fi
exit 90
EOF
cat > "$WORK_DIR/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
printf 'journalctl %s\n' "$*" >> "$FIXTURE_UNEXPECTED_CALLS"
exit 90
EOF
cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
printf 'ssh %s\n' "$*" >> "$FIXTURE_UNEXPECTED_CALLS"
exit 90
EOF
chmod 755 "$WORK_DIR/bin/systemctl" "$WORK_DIR/bin/journalctl" "$WORK_DIR/bin/ssh"
export PATH="$WORK_DIR/bin:$PATH"

write_state() {
  local directory="$1" unit="$2" state="$3" finished_at='' exit_code=''
  if [[ "$state" != running ]]; then
    finished_at=2026-10-11T10:01:00Z
    exit_code=0
  fi
  cat > "$directory/$unit.state" <<EOF
schema_version=1
unit=$unit
target=986
state=$state
started_at=2026-10-11T10:00:00Z
finished_at=$finished_at
exit_code=$exit_code
type=update
source=webui
interactive=false
EOF
}

# A 53-row local history and ten pending remote references exercise the cached
# contract, including all common result states and an unreadable identity.
for index in $(seq -w 1 50); do
  case $((10#$index % 5)) in
    0) state=running ;;
    1) state=completed ;;
    2) state=completed_with_warnings ;;
    3) state=failed ;;
    4) state=interrupted ;;
  esac
  write_state "$WORK_DIR/jobs" "ultimate-updater-update-test-$index" "$state"
done
for unit in \
  ultimate-updater-update-host-20261205-154055-034389016-3727462 \
  ultimate-updater-update-host-active-test \
  ultimate-updater-update-host-query-error; do
  write_state "$WORK_DIR/jobs" "$unit" running
done
cat > "$WORK_DIR/jobs/ultimate-updater-update-malformed-state.state" <<'EOF'
unit=ultimate-updater-update-not-the-filename
target=986
state=running
EOF
cat > "$WORK_DIR/jobs/ultimate-updater-update-duplicate-state.state" <<'EOF'
schema_version=1
unit=ultimate-updater-update-duplicate-state
target=986
target=987
state=running
EOF
for index in $(seq -w 1 10); do
  unit="ultimate-updater-update-986-cache-${index}"
  cat > "$WORK_DIR/jobs/remote/$unit.ref" <<EOF
schema_version=1
unit=$unit
target=986
owner_node=test-node1
owner_host=127.0.0.1
port=22
registered_at=2026-10-11T10:00:00Z
status_refresh=pending
workspace=
EOF
done
printf '%s\t986\tcompleted\t2026-10-11T10:00:00Z\t2026-10-11T10:01:00Z\t0\tupdate\tnode2\twebui\tfalse\tfalse\n' \
  "ultimate-updater-update-986-cache-02" > "$WORK_DIR/jobs/remote/ultimate-updater-update-986-cache-02.cache"

UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" \
  UU_MAX_COMPLETED_JOBS=0 timeout 5 "$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/list"
test "$(wc -l < "$WORK_DIR/list")" -eq 65
awk -F '\t' '$1 == "ultimate-updater-update-986-cache-01" && $2 == "986" && $3 == "remote_unavailable" { found=1 } END { exit !found }' "$WORK_DIR/list"
awk -F '\t' '$1 == "ultimate-updater-update-986-cache-02" && $2 == "986" && $3 == "completed" && $8 == "node2" { found=1 } END { exit !found }' "$WORK_DIR/list"
awk -F '\t' '$1 == "ultimate-updater-update-malformed-state" && $2 == "unknown" && $3 == "unresolved" { found=1 } END { exit !found }' "$WORK_DIR/list"
awk -F '\t' '$1 == "ultimate-updater-update-duplicate-state" && $2 == "unknown" && $3 == "unresolved" { found=1 } END { exit !found }' "$WORK_DIR/list"
awk -F '\t' '$1 == "ultimate-updater-update-host-20261205-154055-034389016-3727462" && $2 == "986" && $3 == "running" { found=1 } END { exit !found }' "$WORK_DIR/list"
awk -F '\t' '$1 == "ultimate-updater-update-host-active-test" && $2 == "986" && $3 == "running" { found=1 } END { exit !found }' "$WORK_DIR/list"
awk -F '\t' '$1 == "ultimate-updater-update-host-query-error" && $2 == "986" && $3 == "running" { found=1 } END { exit !found }' "$WORK_DIR/list"
grep -Fxq 'state=running' "$WORK_DIR/jobs/ultimate-updater-update-host-20261205-154055-034389016-3727462.state"
[[ ! -s "$FIXTURE_UNEXPECTED_CALLS" ]]

# Histories from empty through 500 jobs use one batched state scan. Each run
# must remain within the API's existing five-second budget, without systemd,
# journal, SSH, or retention side effects.
for count in 0 10 50 100 500; do
  directory="$WORK_DIR/bench/$count/jobs"
  mkdir -p "$directory/remote"
  for ((index = 1; index <= count; index++)); do
    case $((index % 6)) in
      0) state=running ;;
      1) state=completed ;;
      2) state=completed_with_warnings ;;
      3) state=failed ;;
      4) state=interrupted ;;
      5) state=cancelled ;;
    esac
    printf -v suffix '%04d' "$index"
    write_state "$directory" "ultimate-updater-update-bench-$suffix" "$state"
  done
  start_ns=$(date +%s%N)
  UU_JOB_STATE_DIR="$directory" UU_REMOTE_JOB_STATE_DIR="$directory/remote" \
    timeout 5 "$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/bench-$count.list"
  end_ns=$(date +%s%N)
  elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
  printf 'cached-list timing: jobs=%s elapsed_ms=%s\n' "$count" "$elapsed_ms"
  test "$elapsed_ms" -lt 5000
  test "$(wc -l < "$WORK_DIR/bench-$count.list")" -eq "$count"
  [[ ! -s "$FIXTURE_UNEXPECTED_CALLS" ]]
done

# A slow local maintenance pass must not hold up the synchronous listing or
# make a running job disappear while systemd evidence is being inspected.
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" \
  UU_MAX_COMPLETED_JOBS=1000 FIXTURE_MAINTENANCE_RUN=true \
  "$ROOT_DIR/job-runner.sh" maintain-local-jobs &
maintenance_pid=$!
deadline=$((SECONDS + 3))
while [[ ! -s "$FIXTURE_MAINTENANCE_LOG" ]] && (( SECONDS < deadline )); do sleep 0.01; done
[[ -s "$FIXTURE_MAINTENANCE_LOG" ]]
deadline=$((SECONDS + 3))
while [[ ! -d "$FIXTURE_SYSTEMCTL_ACTIVE" ]] && (( SECONDS < deadline )); do sleep 0.005; done
[[ -d "$FIXTURE_SYSTEMCTL_ACTIVE" ]]
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" \
  UU_MAX_COMPLETED_JOBS=1000 FIXTURE_MAINTENANCE_RUN=true \
  "$ROOT_DIR/job-runner.sh" maintain-local-jobs
[[ ! -e "$FIXTURE_SYSTEMCTL_OVERLAP" ]]
start_ns=$(date +%s%N)
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" \
  timeout 2 "$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/list.during-maintenance"
elapsed_ms=$(( ($(date +%s%N) - start_ns) / 1000000 ))
test "$elapsed_ms" -lt 2000
test "$(wc -l < "$WORK_DIR/list.during-maintenance")" -eq 65
awk -F '\t' '$1 == "ultimate-updater-update-host-20261205-154055-034389016-3727462" && $3 == "running" { found=1 } END { exit !found }' \
  "$WORK_DIR/list.during-maintenance"
[[ ! -s "$FIXTURE_UNEXPECTED_CALLS" ]]
wait "$maintenance_pid"

echo 'cached job list tests: PASS'
