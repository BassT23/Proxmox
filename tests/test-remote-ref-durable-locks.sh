#!/usr/bin/env bash
# Exercise per-reference durable locks, legacy sentinels, and process-abort recovery.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
cleanup() {
  if [[ -n "${WORKER_PGID:-}" ]]; then
    kill -KILL -- "-$WORKER_PGID" 2>/dev/null || true
  fi
  if [[ -n "${LAUNCHER_PID:-}" ]]; then
    wait "$LAUNCHER_PID" 2>/dev/null || true
  fi
  rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT

JOBS="$WORK_DIR/jobs"
REFS="$JOBS/remote"
REMOTE_JOBS="$WORK_DIR/worker-state"
STATUS_FILE="$WORK_DIR/status.json"
COROSYNC_CONFIG="$WORK_DIR/corosync.conf"
mkdir -p "$REFS" "$REMOTE_JOBS" "$WORK_DIR/bin"
cat > "$COROSYNC_CONFIG" <<'EOF'
nodelist {
  node {
    name: lab-node
    nodeid: 1
    ring0_addr: 127.0.0.1
  }
}
EOF

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
command_text="${!#}"
[[ "${SSH_DOWN:-false}" != true ]] || exit 255
if [[ "$command_text" == *'os.lstat'* ]]; then
  for descriptor in /proc/$$/fd/*; do
    [[ "$(readlink "$descriptor" 2>/dev/null || true)" != "${REMOTE_LOCK_PATH:-}" ]] || {
      printf 'lock descriptor inherited by remote child\n' >> "$LOCK_FD_LEAK_LOG"
      exit 97
    }
  done
  printf 'workspace-probe\n' >> "$PROBE_LOG"
  if [[ "${BLOCK_PROBES:-false}" == true ]]; then
    : > "$SSH_ENTER_DIR/$$"
    while [[ ! -e "$SSH_RELEASE_FILE" ]]; do sleep 0.02; done
  fi
fi
exec bash -c "$command_text"
EOF

cat > "$WORK_DIR/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'journal-query\n' >> "$JOURNAL_QUERY_LOG"
cat -- "$JOURNAL_FIXTURE_FILE"
EOF

cat > "$WORK_DIR/bin/logger" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$LOGGER_LOG"
EOF

cat > "$WORK_DIR/bin/pvesh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${2:-}" in
  /nodes/lab-node/lxc/113/config|/nodes/lab-node/lxc/114/config)
    printf '{}\n'
    ;;
  /nodes/lab-node/tasks)
    if [[ "${PVE_ACTIVE_TASK:-false}" == true ]]; then
      printf '[{"upid":"opaque-fixture-task"}]\n'
    else
      printf '[]\n'
    fi
    ;;
  *) exit 2 ;;
esac
EOF

cat > "$WORK_DIR/check-cli" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  check|check-node) printf 'fresh-check %s\n' "$*" >> "$CHECK_LOG" ;;
  status-import) printf 'status-import %s\n' "$*" >> "$CHECK_LOG" ;;
  *) exit 2 ;;
esac
EOF

cat > "$WORK_DIR/status-model.sh" <<'EOF'
#!/usr/bin/env bash
STATUS_MODEL_VALIDATE_TARGET_FILE() { return 0; }
EOF
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/journalctl" \
  "$WORK_DIR/bin/logger" "$WORK_DIR/bin/pvesh" "$WORK_DIR/check-cli"

export PATH="$WORK_DIR/bin:$PATH"
export JOURNAL_FIXTURE_FILE="$WORK_DIR/journal.jsonl"
export JOURNAL_QUERY_LOG="$WORK_DIR/journal-queries.log"
export LOGGER_LOG="$WORK_DIR/logger.log"
export PROBE_LOG="$WORK_DIR/probes.log"
export LOCK_FD_LEAK_LOG="$WORK_DIR/lock-fd-leaks.log"
export CHECK_LOG="$WORK_DIR/check.log"
export UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":113,"node":"lab-node"},{"type":"lxc","vmid":114,"node":"lab-node"}]'
: > "$JOURNAL_FIXTURE_FILE"
: > "$JOURNAL_QUERY_LOG"
: > "$LOGGER_LOG"
: > "$PROBE_LOG"
: > "$LOCK_FD_LEAK_LOG"
: > "$CHECK_LOG"

runner() {
  local unit="${1:-}" target="${2:-113}"
  UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
    UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
    UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" UU_STATUS_MODEL_FILE="$STATUS_FILE" \
    STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
    STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
    UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
    REMOTE_LOCK_PATH="$REFS/.locks/$unit.lock" "$ROOT_DIR/job-runner.sh" list --target "$target"
}

create_ref() {
  local unit="$1" target="$2" workspace="$3" invocation="$4"
  local started finished registered
  registered=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  started=$(date -u -d '2 seconds ago' +%s%6N)
  finished=$(date -u -d '1 second ago' +%s%6N)
  printf 'schema_version=1\nunit=%s\ntarget=%s\nowner_node=lab-node\nowner_host=127.0.0.1\nport=22\nregistered_at=%s\nstatus_refresh=pending\nworkspace=%s\nstatus_scope=single\n' \
    "$unit" "$target" "$registered" "$workspace" > "$REFS/$unit.ref"
  printf 'schema_version=1\nunit=%s\ntarget=%s\nstate=failed\nstarted_at=2026-12-27T18:00:00Z\nfinished_at=2026-12-27T18:00:01Z\nexit_code=1\ntype=update\nsource=remote\nowner_node=lab-node\ninteractive=false\nworker_invocation_id=%s\n' \
    "$unit" "$target" "$invocation" > "$REMOTE_JOBS/$unit.state"
  python3 - "$JOURNAL_FIXTURE_FILE" "$unit" "$invocation" "$started" "$finished" <<'PY'
import json
import sys
path, unit, invocation, started, finished = sys.argv[1:]
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd",
     "_SOURCE_REALTIME_TIMESTAMP": started},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7ad2d189f7e94e70a38c781354912448", "UNIT_RESULT": "success",
     "_PID": "1", "_COMM": "systemd",
     "_SOURCE_REALTIME_TIMESTAMP": finished},
]
with open(path, "a", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
}

make_status() {
  local node="${1:-lab-node}" active="${2:-false}"
  python3 - "$STATUS_FILE" "$node" "$active" <<'PY'
import json
import sys
path, node, active = sys.argv[1:]
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [
        {"id": "113", "type": "lxc", "node": node,
         "package_mutation_in_progress": active == "true"},
        {"id": "114", "type": "lxc", "node": node,
         "package_mutation_in_progress": False},
    ]}, output)
    output.write("\n")
PY
}

assert_pending() {
  local unit="$1"
  grep -Fxq 'status_refresh=pending' "$REFS/$unit.ref"
}

write_ownerless_legacy_lock() {
  local unit="$1"
  mkdir "$REFS/$unit.ref.refresh.lock"
}

# Ownerless legacy locks are never age-reaped. A normal refresh stays pending;
# only a separately confirmed, evidence-backed recovery command can remove it.
unit='ultimate-updater-update-113-legacy-lock-1'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-1-2-3 0123456789abcdef0123456789abcdef
write_ownerless_legacy_lock "$unit"
make_status lab-node false
runner "$unit" 113 >/dev/null 2> "$WORK_DIR/legacy-blocked.err"
assert_pending "$unit"
test -d "$REFS/$unit.ref.refresh.lock"
if UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
  UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
  UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
  "$ROOT_DIR/job-runner.sh" recover-remote-lock "$unit" NO_CONFIRMATION >/dev/null 2>&1; then
  printf 'legacy lock recovery accepted missing operator attestation\n' >&2
  exit 1
fi
test -d "$REFS/$unit.ref.refresh.lock"
UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
  UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
  UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
  "$ROOT_DIR/job-runner.sh" recover-remote-lock "$unit" I_HAVE_VERIFIED_NO_LEGACY_PROCESS >/dev/null
test ! -e "$REFS/$unit.ref.refresh.lock"
[[ "$(awk -F= '$1 == "worker_invocation_id" {print $2}' "$REFS/$unit.ref")" == 0123456789abcdef0123456789abcdef ]]

# A live owner marker, an active PVE task, an unreachable owner, or a mutation
# reservation each blocks lock removal. Terminal journal identity may be
# recorded as provenance before the latter safety gates reject recovery.
unit='ultimate-updater-update-113-live-legacy-2'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-4-5-6 fedcba9876543210fedcba9876543210
mkdir "$REFS/$unit.ref.refresh.lock"
printf 'schema_version=1\nunit=%s\nrole=refresh\npid=%s\nboot_id=%s\nstart_ticks=%s\n' \
  "$unit" "$$" "$(</proc/sys/kernel/random/boot_id)" \
  "$(awk '{print $22}' "/proc/$$/stat")" > "$REFS/$unit.ref.refresh.lock/.uu-owner"
runner "$unit" 113 >/dev/null 2>&1
assert_pending "$unit"
test -f "$REFS/$unit.ref.refresh.lock/.uu-owner"

unit='ultimate-updater-update-113-active-pve-task-3'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-7-8-9 11111111111111111111111111111111
write_ownerless_legacy_lock "$unit"
make_status lab-node false
if PVE_ACTIVE_TASK=true UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
  UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
  UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
  "$ROOT_DIR/job-runner.sh" recover-remote-lock "$unit" I_HAVE_VERIFIED_NO_LEGACY_PROCESS >/dev/null 2>&1; then
  printf 'legacy recovery ignored active Proxmox task\n' >&2
  exit 1
fi
test -d "$REFS/$unit.ref.refresh.lock"

unit='ultimate-updater-update-113-active-mutation-4'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-10-11-12 22222222222222222222222222222222
write_ownerless_legacy_lock "$unit"
make_status lab-node true
if UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
  UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
  UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
  "$ROOT_DIR/job-runner.sh" recover-remote-lock "$unit" I_HAVE_VERIFIED_NO_LEGACY_PROCESS >/dev/null 2>&1; then
  printf 'legacy recovery ignored active package mutation\n' >&2
  exit 1
fi
test -d "$REFS/$unit.ref.refresh.lock"

unit='ultimate-updater-update-113-unreachable-owner-30'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-28-29-30 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
write_ownerless_legacy_lock "$unit"
make_status lab-node false
if SSH_DOWN=true UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
  UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
  UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
  "$ROOT_DIR/job-runner.sh" recover-remote-lock "$unit" I_HAVE_VERIFIED_NO_LEGACY_PROCESS >/dev/null 2>&1; then
  printf 'legacy recovery accepted an unreachable owner\n' >&2
  exit 1
fi
test -d "$REFS/$unit.ref.refresh.lock"

unit='ultimate-updater-update-113-owner-changed-31'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-31-32-33 bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
write_ownerless_legacy_lock "$unit"
make_status lab-node false
if UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":113,"node":"different-node"}]' \
  UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
  UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
  UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
  "$ROOT_DIR/job-runner.sh" recover-remote-lock "$unit" I_HAVE_VERIFIED_NO_LEGACY_PROCESS >/dev/null 2>&1; then
  printf 'legacy recovery accepted a changed owner\n' >&2
  exit 1
fi
test -d "$REFS/$unit.ref.refresh.lock"

# A completed terminal journal with a missing workspace is retired without
# importing or manufacturing an updater result. Flock files remain stable.
unit='ultimate-updater-update-114-lock-basic-5'
# Keep this positive retirement case on the other fixture target. The target
# 113 refs above intentionally include a still-blocked mutation; combining
# them made this assertion depend on filesystem iteration order.
create_ref "$unit" 114 /tmp/ultimate-updater-update-node-13-14-15 33333333333333333333333333333333
REMOTE_LOCK_PATH="$REFS/.locks/$unit.lock" runner "$unit" 114 >/dev/null
grep -Fxq 'status_refresh=retired' "$REFS/$unit.ref"
test -f "$REFS/.locks/$unit.lock"
test ! -s "$LOCK_FD_LEAK_LOG"
test -d "$REFS/.locks"

# Two reconcilers for one ref serialize. A concurrent registration runs
# retention cleanup, which must see the same lock and cannot retire, delete,
# or duplicate the in-flight handoff.
unit='ultimate-updater-update-113-same-ref-6'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-16-17-18 44444444444444444444444444444444
mkdir "$WORK_DIR/entered-same"
export SSH_ENTER_DIR="$WORK_DIR/entered-same"
export SSH_RELEASE_FILE="$WORK_DIR/release-same"
export BLOCK_PROBES=true
REMOTE_LOCK_PATH="$REFS/.locks/$unit.lock" runner "$unit" 113 > "$WORK_DIR/first.out" 2>&1 &
first_pid=$!
for _ in $(seq 1 200); do
  [[ -n "$(find "$SSH_ENTER_DIR" -mindepth 1 -maxdepth 1 -type f -print -quit)" ]] && break
  sleep 0.02
done
[[ -n "$(find "$SSH_ENTER_DIR" -mindepth 1 -maxdepth 1 -type f -print -quit)" ]]
probe_count_before=$(wc -l < "$PROBE_LOG")
UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
  UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" UU_STATUS_MODEL_FILE="$STATUS_FILE" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
  UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" \
  "$ROOT_DIR/job-runner.sh" record-remote \
  ultimate-updater-update-node-lab-node-cleanup-7 node-lab-node lab-node 127.0.0.1 22 \
  > "$WORK_DIR/second.out" 2>&1 &
second_pid=$!
wait "$second_pid"
[[ $(wc -l < "$PROBE_LOG") -eq "$probe_count_before" ]]
assert_pending "$unit"
touch "$SSH_RELEASE_FILE"
wait "$first_pid"
grep -Fxq 'status_refresh=retired' "$REFS/$unit.ref"
unset BLOCK_PROBES

# Separate reference locks permit independent reconciliation at the same time.
unit_a='ultimate-updater-update-113-independent-a-7'
unit_b='ultimate-updater-update-114-independent-b-8'
create_ref "$unit_a" 113 /tmp/ultimate-updater-update-node-19-20-21 55555555555555555555555555555555
create_ref "$unit_b" 114 /tmp/ultimate-updater-update-node-22-23-24 66666666666666666666666666666666
mkdir "$WORK_DIR/entered-distinct"
export SSH_ENTER_DIR="$WORK_DIR/entered-distinct"
export SSH_RELEASE_FILE="$WORK_DIR/release-distinct"
export BLOCK_PROBES=true
REMOTE_LOCK_PATH="$REFS/.locks/$unit_a.lock" runner "$unit_a" 113 > "$WORK_DIR/a.out" 2>&1 &
first_pid=$!
REMOTE_LOCK_PATH="$REFS/.locks/$unit_b.lock" runner "$unit_b" 114 > "$WORK_DIR/b.out" 2>&1 &
second_pid=$!
for _ in $(seq 1 200); do
  entered_count=$(find "$SSH_ENTER_DIR" -mindepth 1 -maxdepth 1 -type f | wc -l)
  (( entered_count >= 2 )) && break
  sleep 0.02
done
(( entered_count >= 2 )) || { printf 'independent refs were globally serialized\n' >&2; exit 1; }
touch "$SSH_RELEASE_FILE"
wait "$first_pid"
wait "$second_pid"
for independent_unit in "$unit_a" "$unit_b"; do
  grep -Fxq 'status_refresh=retired' "$REFS/$independent_unit.ref" || {
    printf 'independent reference was not retired: %s\n' "$independent_unit" >&2
    cat "$REFS/$independent_unit.ref" "$WORK_DIR/a.out" "$WORK_DIR/b.out" "$LOGGER_LOG" >&2
    exit 1
  }
done
unset BLOCK_PROBES

# SIGTERM/SIGKILL of the complete operation process group releases flock and
# leaves only provably stale sentinels; the next regular reconciliation recovers.
for signal in TERM KILL; do
  if [[ "$signal" == TERM ]]; then
    unit='ultimate-updater-update-113-sigterm-9'
    invocation=77777777777777777777777777777777
  else
    unit='ultimate-updater-update-113-sigkill-10'
    invocation=88888888888888888888888888888888
  fi
  create_ref "$unit" 113 "/tmp/ultimate-updater-update-node-$RANDOM-$RANDOM-$RANDOM" "$invocation"
  mkdir "$WORK_DIR/entered-$signal"
  SSH_ENTER_DIR="$WORK_DIR/entered-$signal" SSH_RELEASE_FILE="$WORK_DIR/release-$signal" \
    BLOCK_PROBES=true REMOTE_LOCK_PATH="$REFS/.locks/$unit.lock" \
    UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
    UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
    UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" UU_STATUS_MODEL_FILE="$STATUS_FILE" \
    STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations" \
    UU_COROSYNC_CONFIG_FILE="$COROSYNC_CONFIG" UU_CHECK_CLI="$WORK_DIR/check-cli" \
    setsid bash -c 'printf "%s\n" "$$" > "$1"; exec "$2" list --target "$3"' \
      _ "$WORK_DIR/worker-pid-$signal" "$ROOT_DIR/job-runner.sh" 113 \
      > "$WORK_DIR/abort-$signal.out" 2>&1 &
  LAUNCHER_PID=$!
  for _ in $(seq 1 200); do
    [[ -s "$WORK_DIR/worker-pid-$signal" ]] && break
    sleep 0.02
  done
  [[ -s "$WORK_DIR/worker-pid-$signal" ]] || { printf 'worker did not start for SIG%s test\n' "$signal" >&2; exit 1; }
  WORKER_PGID=$(<"$WORK_DIR/worker-pid-$signal")
  for _ in $(seq 1 200); do
    [[ -n "$(find "$WORK_DIR/entered-$signal" -mindepth 1 -maxdepth 1 -type f -print -quit)" ]] && break
    sleep 0.02
  done
  [[ -n "$(find "$WORK_DIR/entered-$signal" -mindepth 1 -maxdepth 1 -type f -print -quit)" ]]
  if [[ "$signal" == TERM ]]; then
    kill -TERM -- "-$WORKER_PGID"
  else
    kill -KILL -- "-$WORKER_PGID"
  fi
  wait "$LAUNCHER_PID" 2>/dev/null || true
  LAUNCHER_PID=""
  WORKER_PGID=""
  touch "$WORK_DIR/release-$signal"
  unset BLOCK_PROBES
  REMOTE_LOCK_PATH="$REFS/.locks/$unit.lock" runner "$unit" 113 >/dev/null 2>&1
  grep -Fxq 'status_refresh=retired' "$REFS/$unit.ref"
  test -f "$REFS/.locks/$unit.lock"
done

# An old-boot marker is safe to reconcile because reboot is proof every local
# process from that boot ended. A live same-boot marker above remains blocked.
unit='ultimate-updater-update-113-old-boot-11'
create_ref "$unit" 113 /tmp/ultimate-updater-update-node-25-26-27 99999999999999999999999999999999
mkdir "$REFS/$unit.ref.refresh.lock"
printf 'schema_version=1\nunit=%s\nrole=refresh\npid=42424242\nboot_id=old-boot-id\nstart_ticks=1\n' \
  "$unit" > "$REFS/$unit.ref.refresh.lock/.uu-owner"
REMOTE_LOCK_PATH="$REFS/.locks/$unit.lock" runner "$unit" 113 >/dev/null
grep -Fxq 'status_refresh=retired' "$REFS/$unit.ref"
test ! -e "$REFS/$unit.ref.refresh.lock"
test ! -s "$LOCK_FD_LEAK_LOG"

printf '%s\n' 'remote reference durable locking: PASS'
