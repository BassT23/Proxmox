#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
REMOTE_DIR="/tmp/ultimate-updater-update-node-$$-410-1"
trap 'rm -rf -- "$WORK_DIR" "$REMOTE_DIR"' EXIT
mkdir -p "$WORK_DIR/jobs/remote" "$WORK_DIR/bin"
cat > "$WORK_DIR/corosync.conf" <<'EOF'
totem {
  version: 2
}
node {
  name: test-node1
  ring0_addr: 127.0.0.1
}
EOF
export UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh"
export UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf"
printf '%s\n' '{"schema_version":1,"targets":[{"id":"986","type":"lxc","node":"test-node1","owner_generation":0,"last_update":{"status":"old","exit_code":99}}]}' > "$WORK_DIR/status.json"
touch "$WORK_DIR/update.conf"

cat > "$WORK_DIR/status-model.sh" <<'EOF'
#!/usr/bin/env bash
STATUS_MODEL_VALIDATE_TARGET_FILE() {
  python3 - "$1" "$2" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
targets = payload.get("targets", [])
raise SystemExit(0 if any(str(item.get("id")) == sys.argv[2] for item in targets) else 1)
PY
}
EOF
chmod 755 "$WORK_DIR/status-model.sh"

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${SSH_DOWN:-false}" != true ]] || exit 1
printf '%s\n' "${!#}" >> "$SSH_LOG"
bash -c "${!#}"
EOF
chmod 755 "$WORK_DIR/bin/ssh"
cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == show && "${2:-}" == ultimate-updater-update-986-running ]] || exit 1
cat <<'DETAILS'
ActiveState=active
LoadState=loaded
SubState=running
MainPID=321
Result=success
ExecMainCode=unknown
ExecMainStatus=0
DETAILS
EOF
chmod 755 "$WORK_DIR/bin/systemctl"
export PATH="$WORK_DIR/bin:$PATH"
export SSH_LOG="$WORK_DIR/ssh.log"

cat > "$WORK_DIR/check.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == status-import && $# -eq 2 ]] || exit 2
cp -- "$2" "$UU_STATUS_MODEL_FILE"
EOF
chmod 755 "$WORK_DIR/check.sh"

make_remote_job() {
  local unit="$1" state="$2" exit_code="$3" status="$4" workspace
  workspace="${5:-$REMOTE_DIR}"
  cat > "$WORK_DIR/jobs/remote/$unit.ref" <<EOF
schema_version=1
unit=$unit
target=986
owner_node=test-node1
owner_generation=0
owner_host=127.0.0.1
port=22
registered_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
status_refresh=pending
workspace=$workspace
EOF
  mkdir -p "$workspace"
  {
    printf 'schema_version=1\nunit=%s\ntarget=986\nstate=%s\n' "$unit" "$state"
    printf 'started_at=2026-10-11T09:11:52Z\nfinished_at=2026-10-11T09:13:44Z\n'
    printf 'exit_code=%s\ntype=update\nmessage=test\nsource=\nguest_job_id=\ninteractive=false\n' "$exit_code"
  } > "$WORK_DIR/jobs/remote/$unit.state"
  printf '{"schema_version":1,"targets":[{"id":"986","type":"lxc","node":"test-node1","owner_generation":0,"last_update":{"status":"%s","timestamp":"2026-10-11T09:13:44Z","exit_code":%s,"pending_before":1},"reachable":true,"updates":{"available":0},"reboot_required":false,"package_checked_at":"2026-10-11T09:13:44Z","package_data_invalidated":false,"package_mutation_in_progress":false}]}\n' "$status" "${exit_code:-0}" > "$workspace/status.json"
}

make_remote_job ultimate-updater-update-986-reconcile completed 0 success
cat >> "$WORK_DIR/jobs/remote/ultimate-updater-update-986-reconcile.state" <<'EOF'
owner_node=test-node1
controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
worker_commit=cccccccccccccccccccccccccccccccccccccccc
EOF
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" list > "$WORK_DIR/list-success"
grep -Fq $'ultimate-updater-update-986-reconcile\t986\tcompleted' "$WORK_DIR/list-success"
SSH_DOWN=true UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" \
  "$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/list-cached"
grep -Fq $'ultimate-updater-update-986-reconcile\t986\tcompleted' "$WORK_DIR/list-cached"
grep -Fxq 'status_refresh=done' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-reconcile.ref"
grep -Fxq 'controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-reconcile.ref"
grep -Fxq 'remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-reconcile.ref"
grep -Fxq 'worker_commit=cccccccccccccccccccccccccccccccccccccccc' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-reconcile.ref"
grep -Eq '"status"[[:space:]]*:[[:space:]]*"success"' "$WORK_DIR/status.json"
test ! -e "$REMOTE_DIR"
grep -Fq 'rm -rf --' "$SSH_LOG"
rm -f "$WORK_DIR/jobs/remote/ultimate-updater-update-986-reconcile.ref" "$WORK_DIR/jobs/remote/ultimate-updater-update-986-reconcile.state"

# Invalid workspaces and owner identities are rejected before any remote
# status read or destructive cleanup command.
invalid_unit=ultimate-updater-update-986-invalid-workspace
invalid_workspace="$WORK_DIR/not-a-remote-workspace"
mkdir -p "$invalid_workspace"
make_remote_job "$invalid_unit" completed 0 success "$invalid_workspace"
: > "$SSH_LOG"
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" reconcile-remote "$invalid_unit" >/dev/null || true
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/$invalid_unit.ref"
[[ ! -s "$SSH_LOG" ]]
test -d "$invalid_workspace"
rm -f "$WORK_DIR/jobs/remote/$invalid_unit.ref" "$WORK_DIR/jobs/remote/$invalid_unit.state"

mismatch_unit=ultimate-updater-update-986-mismatch-owner
make_remote_job "$mismatch_unit" completed 0 success
sed -i 's/^owner_host=.*/owner_host=127.0.0.2/' "$WORK_DIR/jobs/remote/$mismatch_unit.ref"
: > "$SSH_LOG"
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" reconcile-remote "$mismatch_unit" >/dev/null || true
[[ ! -s "$SSH_LOG" ]]
test -d "$REMOTE_DIR"
rm -f "$WORK_DIR/jobs/remote/$mismatch_unit.ref" "$WORK_DIR/jobs/remote/$mismatch_unit.state"

unknown_unit=ultimate-updater-update-986-unknown-owner
make_remote_job "$unknown_unit" completed 0 success
sed -i 's/^owner_node=.*/owner_node=unknown-node/' "$WORK_DIR/jobs/remote/$unknown_unit.ref"
: > "$SSH_LOG"
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" reconcile-remote "$unknown_unit" >/dev/null || true
[[ ! -s "$SSH_LOG" ]]
test -d "$REMOTE_DIR"
rm -f "$WORK_DIR/jobs/remote/$unknown_unit.ref" "$WORK_DIR/jobs/remote/$unknown_unit.state"

ambiguous_unit=ultimate-updater-update-986-ambiguous-owner
make_remote_job "$ambiguous_unit" completed 0 success
cat > "$WORK_DIR/ambiguous-corosync.conf" <<'EOF'
node {
  name: test-node1
  ring0_addr: 127.0.0.1
}
node {
  name: test-node1
  ring0_addr: 127.0.0.2
}
EOF
: > "$SSH_LOG"
UU_COROSYNC_CONFIG_FILE="$WORK_DIR/ambiguous-corosync.conf" \
  UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" reconcile-remote "$ambiguous_unit" >/dev/null || true
[[ ! -s "$SSH_LOG" ]]
test -d "$REMOTE_DIR"
rm -f "$WORK_DIR/jobs/remote/$ambiguous_unit.ref" "$WORK_DIR/jobs/remote/$ambiguous_unit.state"

# A terminal remote failure is still successfully reconciled.
make_remote_job ultimate-updater-update-986-failed failed 7 failed
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" list >/dev/null
grep -Fxq 'status_refresh=done' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-failed.ref"
! grep -q '^worker_commit=' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-failed.ref"
grep -Eq '"status"[[:space:]]*:[[:space:]]*"failed"' "$WORK_DIR/status.json"
grep -Eq '"exit_code"[[:space:]]*:[[:space:]]*7' "$WORK_DIR/status.json"
rm -f "$WORK_DIR/jobs/remote/ultimate-updater-update-986-failed.ref" "$WORK_DIR/jobs/remote/ultimate-updater-update-986-failed.state"

# Provenance is not attached when the worker state belongs to another
# operation, even if its identity and terminal state otherwise look valid.
mismatch_operation_unit=ultimate-updater-update-986-mismatch-operation
make_remote_job "$mismatch_operation_unit" completed 0 success
cat >> "$WORK_DIR/jobs/remote/$mismatch_operation_unit.ref" <<'EOF'
operation_id=uu-op-20261011T091100000000001-1
EOF
cat >> "$WORK_DIR/jobs/remote/$mismatch_operation_unit.state" <<'EOF'
operation_id=uu-op-20261011T091100000000002-2
owner_node=test-node1
controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
worker_commit=cccccccccccccccccccccccccccccccccccccccc
EOF
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" reconcile-remote "$mismatch_operation_unit" >/dev/null
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/$mismatch_operation_unit.ref"
! grep -q '^worker_commit=' "$WORK_DIR/jobs/remote/$mismatch_operation_unit.ref"
[[ ! -e "$WORK_DIR/jobs/remote/$mismatch_operation_unit.cache" ]] ||
  ! grep -Fq 'REMOTE_WORKER_PROVENANCE' "$WORK_DIR/jobs/remote/$mismatch_operation_unit.cache"
rm -f "$WORK_DIR/jobs/remote/$mismatch_operation_unit.ref" "$WORK_DIR/jobs/remote/$mismatch_operation_unit.state" "$WORK_DIR/jobs/remote/$mismatch_operation_unit.cache"

# A transport failure remains pending and can be reconciled later.
make_remote_job ultimate-updater-update-986-retry completed 0 success
SSH_DOWN=true UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" list >/dev/null
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-retry.ref"
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" list >/dev/null
grep -Fxq 'status_refresh=done' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-retry.ref"

# Running jobs are not imported or restarted.
make_remote_job ultimate-updater-update-986-running running '' success
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  "$ROOT_DIR/job-runner.sh" list >/dev/null
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/ultimate-updater-update-986-running.ref"

echo 'remote status reconciliation tests: PASS'
