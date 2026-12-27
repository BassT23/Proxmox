#!/usr/bin/env bash
# shellcheck disable=SC2317,SC2154
# Remote references without accepted status handback stay pending regardless
# of age. Cleanup may prune only references already terminally imported or
# explicitly retired; it never deletes a pending worker artifact.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
WS_DIRS=()
cleanup() {
  rm -rf -- "$WORK_DIR"
  [[ ${#WS_DIRS[@]} -eq 0 ]] || rm -rf -- "${WS_DIRS[@]}"
}
trap cleanup EXIT
JOBS="$WORK_DIR/jobs"
REFS="$JOBS/remote"
REMOTE_JOBS="$WORK_DIR/remote-jobs"
COROSYNC_CONFIG="$WORK_DIR/corosync.conf"
INTERNAL_SSH_CONFIG="$WORK_DIR/internal-ssh.conf"
SSH_LOG="$WORK_DIR/ssh.log"
mkdir -p "$REFS" "$WORK_DIR/bin" "$REMOTE_JOBS"
: > "$SSH_LOG"
cat > "$COROSYNC_CONFIG" <<'EOF'
nodelist {
    node {
        name: test-node
        nodeid: 1
        ring0_addr: 127.0.0.1
    }
}
EOF

# The node is local: the mock ssh runs the command it is given, unless the node
# is marked down.
cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${SSH_DOWN:-false}" != true ]] || exit 255
command="${!#}"
if [[ "$command" == rm\ -rf\ --\ * ]]; then
  printf '%s\n' "$command" >> "$SSH_LOG"
  [[ "${SSH_RM_FAIL:-false}" != true ]] || exit 17
  [[ -z "${SSH_DELAY:-}" ]] || sleep "$SSH_DELAY"
fi
bash -c "$command"
EOF
cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == show ]] || exit 2
if [[ "${MOCK_SYSTEMD_ACTIVE:-false}" == true ]]; then
  printf '%s\n' 'ActiveState=active' 'LoadState=loaded' 'SubState=running' \
    'MainPID=1234' 'Result=success' 'ExecMainCode=unknown' 'ExecMainStatus=0'
else
  exit 1
fi
EOF
cat > "$WORK_DIR/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat > "$WORK_DIR/check-cli" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  check|check-node|status-import) exit 0 ;;
  *) exit 2 ;;
esac
EOF
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/systemctl" "$WORK_DIR/bin/journalctl" "$WORK_DIR/check-cli"
export PATH="$WORK_DIR/bin:$PATH" SSH_LOG

COUNTER=0
# make_ref <name> <done|pending> <age in days> <workspace mode: real|none|foreign>
# Sets REF_UNIT and WS_<name> (no command substitution: the helper must run in this shell).
make_ref() {
  local name=$1 refresh=$2 days=$3 mode=$4 worker_state="${5:-completed}" unit workspace=""
  COUNTER=$((COUNTER + 1))
  unit="ultimate-updater-update-node-test-$name-$$-$COUNTER"
  case "$mode" in
    real)
      workspace="/tmp/ultimate-updater-update-node-$$-$COUNTER-$COUNTER"
      mkdir -p "$workspace"
      WS_DIRS+=("$workspace")
      ;;
    foreign)
      # A hand-edited reference must never lead to a removal outside the
      # workspace pattern.
      workspace="$WORK_DIR/not-a-workspace-$name"
      mkdir -p "$workspace"
      ;;
  esac
  printf -v "WS_$name" '%s' "$workspace"
  {
    printf 'schema_version=1\nunit=%s\ntarget=node-test-node\nowner_node=test-node\nowner_host=127.0.0.1\nport=22\n' "$unit"
    printf 'registered_at=%s\nstatus_refresh=%s\nworkspace=%s\n' \
      "$(date -u -d "$days days ago" '+%Y-%m-%dT%H:%M:%SZ')" "$refresh" "$workspace"
  } > "$REFS/$unit.ref"
  printf 'schema_version=1\nunit=%s\ntarget=node-test-node\nstate=%s\nstarted_at=2026-10-01T10:00:00Z\nfinished_at=%s\nexit_code=%s\ntype=update\nsource=remote\ninteractive=false\n' \
    "$unit" "$worker_state" \
    "$([[ "$worker_state" == running ]] || printf '2026-10-01T10:01:00Z')" \
    "$([[ "$worker_state" == running ]] || printf '0')" > "$REMOTE_JOBS/$unit.state"
  printf '%s\tnode-test-node\tcompleted\t\t\t0\n' "$unit" > "$REFS/$unit.cache"
  REF_UNIT=$unit
}

runner() {
  UU_JOB_STATE_DIR="$JOBS" UU_LOCAL_FILES="$ROOT_DIR" \
    UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" \
    UU_INTERNAL_SSH_CONFIG_FILE="$INTERNAL_SSH_CONFIG" \
    UU_CHECK_CLI="$WORK_DIR/check-cli" \
    UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
    STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
    STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
    UU_REMOTE_REF_DONE_DAYS="${DONE_DAYS:-7}" \
    UU_REMOTE_REF_PENDING_DAYS="${PENDING_DAYS:-14}" \
    bash "$ROOT_DIR/job-runner.sh" "$@"
}

present() { [[ -f "$REFS/$1.ref" ]]; }
# "! present" never trips set -e, so assert absence through a function.
absent() {
  if present "$1"; then
    printf 'Expected remote reference to be pruned: %s\n' "$1" >&2
    sed -n '1,12p' "$REFS/$1.ref" >&2
    return 1
  fi
}

make_ref old_done "done" 10 none; old_done=$REF_UNIT
make_ref new_done "done" 2 none; new_done=$REF_UNIT
make_ref old_pending pending 20 real; old_pending=$REF_UNIT
make_ref new_pending pending 3 real; new_pending=$REF_UNIT
make_ref down_pending pending 20 real; down_pending=$REF_UNIT
make_ref with_state "done" 30 none; with_state=$REF_UNIT
printf 'schema_version=1\nunit=%s\ntarget=node-test-node\nstate=completed\n' "$with_state" > "$JOBS/$with_state.state"
make_ref refreshing "done" 30 none; refreshing=$REF_UNIT
mkdir "$REFS/$refreshing.ref.refresh.lock"
make_ref foreign pending 20 foreign; foreign=$REF_UNIT

# 1. Done refs age out. Pending refs never age out, including when their owner
#    is unreachable or the worker state says terminal but its artifact is not
#    yet imported/reconciled.
SSH_DOWN=true runner list >/dev/null 2>&1 || true
present "$down_pending"
present "$old_pending"
test -d "$WS_down_pending"
runner list >/dev/null 2>&1 || true
absent "$old_done"
present "$old_pending"
test -d "$WS_old_pending"
test ! -e "$REFS/$old_done.cache"

# 2. Everything that must survive.
present "$new_done"
present "$new_pending"
test -d "$WS_new_pending"
present "$with_state"          # owned by the job retention
present "$refreshing"          # an import is running
# A pending reference with a foreign path is retained and cannot trigger cleanup.
present "$foreign"
test -d "$WS_foreign"
# Owner reachability alone does not age-retire an unresolved reference; normal
# refresh/reconciliation must first account for its worker artifact.
present "$down_pending"
test -d "$WS_down_pending"

# 3. Pending workspaces are not removed by retention, even with valid owner
#    identity. Unknown and contradictory owner pairs likewise remain untouched.
JOBS="$WORK_DIR/identity-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref valid pending 20 real; valid=$REF_UNIT
make_ref unknown pending 20 real; unknown=$REF_UNIT
sed -i 's/^owner_node=.*/owner_node=unknown-node/' "$REFS/$unknown.ref"
make_ref mismatch pending 20 real; mismatch=$REF_UNIT
sed -i 's/^owner_host=.*/owner_host=127.0.0.2/' "$REFS/$mismatch.ref"
runner list >/dev/null 2>&1 || true
present "$valid"
test -d "$WS_valid"
present "$unknown"
test -d "$WS_unknown"
present "$mismatch"
test -d "$WS_mismatch"
! grep -Fq "$WS_valid" "$SSH_LOG"
! grep -Fq "$WS_unknown" "$SSH_LOG"
! grep -Fq "$WS_mismatch" "$SSH_LOG"

# 4. A legacy fallback without a verifiable cluster inventory fails closed.
JOBS="$WORK_DIR/no-inventory-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref no_inventory pending 20 real; no_inventory=$REF_UNIT
COROSYNC_CONFIG="$WORK_DIR/missing-corosync.conf" runner list >/dev/null 2>&1 || true
present "$no_inventory"
test -d "$WS_no_inventory"
test ! -s "$SSH_LOG"
COROSYNC_CONFIG="$WORK_DIR/corosync.conf"

# 5. Concurrent cleanup cannot delete or rewrite a pending reference.
JOBS="$WORK_DIR/parallel-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref parallel pending 20 real; parallel=$REF_UNIT
( SSH_DELAY=0.2 runner list >/dev/null 2>&1 ) & first_pid=$!
( SSH_DELAY=0.2 runner list >/dev/null 2>&1 ) & second_pid=$!
wait "$first_pid"
wait "$second_pid"
present "$parallel"
test -d "$WS_parallel"
test ! -s "$SSH_LOG"
test ! -e "$REFS/$parallel.ref.prune.lock"

# 6. A pending reference with a remotely failing cleanup command is never sent
#    a destructive cleanup command and remains available for regular recovery.
JOBS="$WORK_DIR/error-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref rm_error pending 20 real; rm_error=$REF_UNIT
SSH_RM_FAIL=true runner list >/dev/null 2>&1 || true
present "$rm_error"
test -d "$WS_rm_error"
test ! -e "$REFS/$rm_error.ref.prune.lock"
test ! -s "$SSH_LOG"

# An aged pending reference cannot authorize pruning while the remote worker's
# persisted state and systemd both show it is still active.
JOBS="$WORK_DIR/active-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref active pending 20 real running; active=$REF_UNIT
MOCK_SYSTEMD_ACTIVE=true runner list >/dev/null 2>&1 || true
present "$active"
test -d "$WS_active"
[[ ! -s "$SSH_LOG" ]]

# 7. record-remote registers the new run and retires the old ones in the same call.
JOBS="$WORK_DIR/jobs"
REFS="$JOBS/remote"
JOBS="$WORK_DIR/retired-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref retired_superseded retired 40 real; retired_superseded=$REF_UNIT
retired_at=$(date -u -d '40 days ago' '+%Y-%m-%dT%H:%M:%SZ')
sed -i "/^registered_at=/a status_refresh_reason=superseded_operation\nstatus_refresh_at=$retired_at" \
  "$REFS/$retired_superseded.ref"
runner list >/dev/null 2>&1 || true
absent "$retired_superseded"
test ! -e "$WS_retired_superseded"
test "$(wc -l < "$SSH_LOG")" -eq 1

JOBS="$WORK_DIR/jobs"
REFS="$JOBS/remote"
make_ref stale "done" 40 none; stale=$REF_UNIT
ws_new="/tmp/ultimate-updater-update-node-$$-9001-9002"
mkdir -p "$ws_new"
WS_DIRS+=("$ws_new")
new_unit="ultimate-updater-update-node-test-registered-$$"
runner record-remote "$new_unit" node-test-node test-node 127.0.0.1 22 "$ws_new"
present "$new_unit"
grep -Fxq 'status_refresh=pending' "$REFS/$new_unit.ref"
absent "$stale"
test -d "$ws_new"
present "$new_done"

# 8. A failed registration is reported and prunes nothing.
make_ref stale2 "done" 40 none; stale2=$REF_UNIT
if runner record-remote "bad unit" node-test-node test-node 127.0.0.1 22 >/dev/null 2>&1; then
  echo "record-remote accepted an invalid unit" >&2
  exit 1
fi
present "$stale2"

# 9. The limits are configurable.
DONE_DAYS=1 runner list >/dev/null 2>&1 || true
absent "$new_done"
present "$new_pending"

printf '%s\n' 'remote reference retention: PASS'
