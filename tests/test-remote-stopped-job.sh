#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/controller/jobs/remote" "$WORK_DIR/worker/jobs" "$WORK_DIR/bin" "$WORK_DIR/config"

cat > "$WORK_DIR/corosync.conf" <<'EOF'
totem {
  version: 2
}
node {
  name: test-node3
  ring0_addr: 127.0.0.3
}
EOF

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
remote_command=${!#}
printf 'call\n' >> "$SSH_LOG"
printf '%s\n' "$remote_command" >> "$REMOTE_COMMAND_LOG"
[[ "${SSH_DOWN:-false}" != true ]] || exit 255
UU_FAKE_REMOTE=true bash -c "$remote_command"
EOF

cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${UU_FAKE_REMOTE:-false}" == true ]] || {
  echo 'controller attempted a local systemd query' >&2
  exit 90
}
[[ "${1:-}" == show ]] || exit 2
printf '%s\n' "$2" >> "$SYSTEMD_LOG"
case "${2:-}" in
  ultimate-updater-update-host-20261205-154055-034389016-3727462)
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
  ultimate-updater-update-host-active-test)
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
  ultimate-updater-update-host-failed-pid-test)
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
  ultimate-updater-update-host-query-error|ultimate-updater-update-host-query-error-cached)
    exit 1
    ;;
  *)
    echo "unexpected systemd unit: ${2:-}" >&2
    exit 2
    ;;
esac
EOF
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/systemctl"

export PATH="$WORK_DIR/bin:$PATH"
export UU_JOB_STATE_DIR="$WORK_DIR/controller/jobs"
export UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/worker/jobs"
export UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh"
export UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf"
export UU_LOCAL_FILES="$WORK_DIR/config"
export UU_INTERNAL_SSH_FILE="$WORK_DIR/config/no-internal-ssh.sh"
export SSH_LOG="$WORK_DIR/ssh.log"
export REMOTE_COMMAND_LOG="$WORK_DIR/remote-command.log"
export SYSTEMD_LOG="$WORK_DIR/systemd.log"
: > "$SSH_LOG"
: > "$REMOTE_COMMAND_LOG"
: > "$SYSTEMD_LOG"

make_remote_job() {
  local unit="$1" state="$2"
  cat > "$UU_JOB_STATE_DIR/remote/$unit.ref" <<EOF
schema_version=1
unit=$unit
target=node-node3
owner_node=test-node3
owner_host=127.0.0.3
port=22
registered_at=2026-12-05T15:40:55Z
status_refresh=pending
workspace=
EOF
  cat > "$UU_REMOTE_JOB_STATE_DIR/$unit.state" <<EOF
schema_version=1
unit=$unit
target=node-node3
state=$state
started_at=2026-12-05T15:40:55Z
finished_at=
exit_code=
type=update
message=
source=webui
interactive=false
EOF
}

stopped_unit=ultimate-updater-update-host-20261205-154055-034389016-3727462
make_remote_job "$stopped_unit" running
printf '%s\t%s\trunning\t2026-12-05T15:40:55Z\t\t\tupdate\ttest-node3\twebui\tfalse\tfalse\n' \
  "$stopped_unit" node-node3 > "$UU_JOB_STATE_DIR/remote/$stopped_unit.cache"
"$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/before-reconcile"
grep -Fq "$stopped_unit"$'\tnode-node3\trunning\t' "$WORK_DIR/before-reconcile"
test ! -s "$SSH_LOG"
"$ROOT_DIR/job-runner.sh" reconcile-remote "$stopped_unit" \
  > "$WORK_DIR/stopped-reconcile" 2> "$WORK_DIR/reconcile-error"
awk -F '\t' -v unit="$stopped_unit" '
  $1 == unit && $2 == "node-node3" && $3 == "interrupted" && $6 == "143" { found=1 }
  END { exit !found }
' "$WORK_DIR/stopped-reconcile"
grep -Fqx 'state=running' "$UU_REMOTE_JOB_STATE_DIR/$stopped_unit.state"
grep -Fq 'Remote post-update status refresh failed' "$WORK_DIR/reconcile-error"
awk -F '\t' -v unit="$stopped_unit" '
  $1 == unit && $3 == "interrupted" && $6 == "143" { found=1 }
  END { exit !found }
' "$UU_JOB_STATE_DIR/remote/$stopped_unit.cache"
grep -Fqx "$stopped_unit" "$SYSTEMD_LOG"
grep -Fq 'systemctl show' "$REMOTE_COMMAND_LOG"
test "$(wc -l < "$SSH_LOG")" -eq 1

# Cached WebUI polling must use the reconciled controller cache without SSH.
active_unit=ultimate-updater-update-host-active-test
failed_pid_unit=ultimate-updater-update-host-failed-pid-test
query_error_unit=ultimate-updater-update-host-query-error
query_error_cached_unit=ultimate-updater-update-host-query-error-cached
make_remote_job "$active_unit" running
make_remote_job "$failed_pid_unit" running
make_remote_job "$query_error_unit" running
make_remote_job "$query_error_cached_unit" running
printf '%s\t%s\tinterrupted\t2026-12-05T15:40:55Z\t2026-12-05T15:41:00Z\t143\tupdate\ttest-node3\twebui\tfalse\tfalse\n' \
  "$query_error_cached_unit" node-node3 > "$UU_JOB_STATE_DIR/remote/$query_error_cached_unit.cache"
"$ROOT_DIR/job-runner.sh" show "$active_unit" > "$WORK_DIR/active-show"
grep -Fq "$active_unit"$'\tnode-node3\trunning\t' "$WORK_DIR/active-show"
"$ROOT_DIR/job-runner.sh" show "$failed_pid_unit" > "$WORK_DIR/failed-pid-show"
grep -Fq "$failed_pid_unit"$'\tnode-node3\trunning\t' "$WORK_DIR/failed-pid-show"
"$ROOT_DIR/job-runner.sh" show "$query_error_unit" > "$WORK_DIR/query-error-show"
grep -Fq "$query_error_unit"$'\tnode-node3\trunning\t' "$WORK_DIR/query-error-show"
"$ROOT_DIR/job-runner.sh" show "$query_error_cached_unit" > "$WORK_DIR/query-error-cached-show"
grep -Fq "$query_error_cached_unit"$'\tnode-node3\tinterrupted\t' "$WORK_DIR/query-error-cached-show"

# An unreachable worker is unresolved, never treated as successfully stopped.
SSH_DOWN=true "$ROOT_DIR/job-runner.sh" show "$query_error_unit" > "$WORK_DIR/unavailable-show"
grep -Fq "$query_error_unit"$'\tnode-node3\tremote_unavailable\t' "$WORK_DIR/unavailable-show"

"$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/cached-list"
awk -F '\t' -v unit="$stopped_unit" '
  $1 == unit && $3 == "interrupted" && $6 == "143" { found=1 }
  END { exit !found }
' "$WORK_DIR/cached-list"
grep -Fq "$active_unit"$'\tnode-node3\trunning\t' "$WORK_DIR/cached-list"
grep -Fq "$failed_pid_unit"$'\tnode-node3\trunning\t' "$WORK_DIR/cached-list"
grep -Fq "$query_error_unit"$'\tnode-node3\trunning\t' "$WORK_DIR/cached-list"
grep -Fq "$query_error_cached_unit"$'\tnode-node3\tinterrupted\t' "$WORK_DIR/cached-list"
test "$(awk -F '\t' '$3 == "running" { count++ } END { print count+0 }' "$WORK_DIR/cached-list")" -eq 3
test "$(wc -l < "$SSH_LOG")" -eq 6
test "$(wc -l < "$SYSTEMD_LOG")" -eq 5

echo 'remote stopped job reconciliation tests: PASS'
