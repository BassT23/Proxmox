#!/usr/bin/env bash
# shellcheck disable=SC2317,SC2154
# Remote node references of a cluster update (record-remote) have no local job
# state, so the job retention never retired them and their worker workspaces
# stayed in /tmp on the node. cleanup_remote_refs retires them by age, and runs
# after record-remote. Fresh ones, ones with a local job state, ones being
# refreshed, and ones whose node cannot be reached are left alone.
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
COROSYNC_CONFIG="$WORK_DIR/corosync.conf"
INTERNAL_SSH_CONFIG="$WORK_DIR/internal-ssh.conf"
SSH_LOG="$WORK_DIR/ssh.log"
mkdir -p "$REFS" "$WORK_DIR/bin"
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
chmod 755 "$WORK_DIR/bin/ssh"
export PATH="$WORK_DIR/bin:$PATH" SSH_LOG

COUNTER=0
# make_ref <name> <done|pending> <age in days> <workspace mode: real|none|foreign>
# Sets REF_UNIT and WS_<name> (no command substitution: the helper must run in this shell).
make_ref() {
  local name=$1 refresh=$2 days=$3 mode=$4 unit workspace=""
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
    printf 'schema_version=1\nunit=%s\ntarget=node-test\nowner_node=test-node\nowner_host=127.0.0.1\nport=22\n' "$unit"
    printf 'registered_at=%s\nstatus_refresh=%s\nworkspace=%s\n' \
      "$(date -u -d "$days days ago" '+%Y-%m-%dT%H:%M:%SZ')" "$refresh" "$workspace"
  } > "$REFS/$unit.ref"
  printf '%s\tnode-test\tcompleted\t\t\t0\n' "$unit" > "$REFS/$unit.cache"
  REF_UNIT=$unit
}

runner() {
  UU_JOB_STATE_DIR="$JOBS" UU_LOCAL_FILES="$ROOT_DIR" \
    UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_INTERNAL_SSH_CONFIG_FILE="$INTERNAL_SSH_CONFIG" \
    UU_REMOTE_REF_DONE_DAYS="${DONE_DAYS:-7}" UU_REMOTE_REF_PENDING_DAYS="${PENDING_DAYS:-14}" \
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
printf 'schema_version=1\nunit=%s\ntarget=node-test\nstate=completed\n' "$with_state" > "$JOBS/$with_state.state"
make_ref refreshing "done" 30 none; refreshing=$REF_UNIT
mkdir "$REFS/$refreshing.ref.refresh.lock"
make_ref foreign pending 20 foreign; foreign=$REF_UNIT

# 1. The retention itself (nothing registered): old ones go, the rest stays. The
#    unreachable node keeps its reference and workspace for a later retry.
SSH_DOWN=true runner list >/dev/null 2>&1 || true
present "$down_pending"
present "$old_pending"        # the same unreachable run: nothing is removed without the node
test -d "$WS_down_pending"
runner list >/dev/null 2>&1 || true
absent "$old_done"
absent "$old_pending"
test ! -e "$WS_old_pending"
test ! -e "$REFS/$old_done.cache"
test ! -e "$REFS/$old_pending.cache"

# 2. Everything that must survive.
present "$new_done"
present "$new_pending"
test -d "$WS_new_pending"
present "$with_state"          # owned by the job retention
present "$refreshing"          # an import is running
# A pending reference with a foreign path is retained and cannot trigger cleanup.
present "$foreign"
test -d "$WS_foreign"
# The reference whose node was unreachable in the first pass is retired now that it answers.
absent "$down_pending"
test ! -e "$WS_down_pending"

# 3. A valid canonical node/host pair may remove the remote workspace. Unknown
#    and contradictory pairs must remain untouched and must not invoke rm -rf.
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
absent "$valid"
test ! -e "$WS_valid"
present "$unknown"
test -d "$WS_unknown"
present "$mismatch"
test -d "$WS_mismatch"
test "$(wc -l < "$SSH_LOG")" -eq 1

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

# 5. The per-reference lock is atomic: two pruners produce one remote cleanup.
JOBS="$WORK_DIR/parallel-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref parallel pending 20 real; parallel=$REF_UNIT
( SSH_DELAY=0.2 runner list >/dev/null 2>&1 ) & first_pid=$!
( SSH_DELAY=0.2 runner list >/dev/null 2>&1 ) & second_pid=$!
wait "$first_pid"
wait "$second_pid"
absent "$parallel"
test ! -e "$WS_parallel"
test "$(wc -l < "$SSH_LOG")" -eq 1
test ! -e "$REFS/$parallel.ref.prune.lock"

# 6. A failed remote cleanup leaves the reference for retry and removes its
#    short-lived lock even though the SSH rm command failed.
JOBS="$WORK_DIR/error-jobs"
REFS="$JOBS/remote"
mkdir -p "$REFS"
: > "$SSH_LOG"
make_ref rm_error pending 20 real; rm_error=$REF_UNIT
SSH_RM_FAIL=true runner list >/dev/null 2>&1 || true
present "$rm_error"
test -d "$WS_rm_error"
test ! -e "$REFS/$rm_error.ref.prune.lock"
test "$(wc -l < "$SSH_LOG")" -eq 1

# 7. record-remote registers the new run and retires the old ones in the same call.
JOBS="$WORK_DIR/jobs"
REFS="$JOBS/remote"
make_ref stale "done" 40 none; stale=$REF_UNIT
ws_new="/tmp/ultimate-updater-update-node-$$-9001-9002"
mkdir -p "$ws_new"
WS_DIRS+=("$ws_new")
new_unit="ultimate-updater-update-node-test-registered-$$"
runner record-remote "$new_unit" node-test test-node 127.0.0.1 22 "$ws_new"
present "$new_unit"
grep -Fxq 'status_refresh=pending' "$REFS/$new_unit.ref"
absent "$stale"
test -d "$ws_new"
present "$new_done"

# 8. A failed registration is reported and prunes nothing.
make_ref stale2 "done" 40 none; stale2=$REF_UNIT
if runner record-remote "bad unit" node-test test-node 127.0.0.1 22 >/dev/null 2>&1; then
  echo "record-remote accepted an invalid unit" >&2
  exit 1
fi
present "$stale2"

# 9. The limits are configurable.
DONE_DAYS=1 runner list >/dev/null 2>&1 || true
absent "$new_done"
present "$new_pending"

printf '%s\n' 'remote reference retention: PASS'
